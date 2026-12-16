# frozen_string_literal: true

module Ingest
  module Tuber
    EVENTS_TUBE = "splat.events"
    TRANSACTIONS_TUBE = "splat.transactions"
    LOGS_TUBE = "splat.logs"
    CHECKINS_TUBE = "splat.checkins"
    FORWARD_TUBE = "splat.forward"
    MAINTENANCE_TUBE = "splat.maintenance"
    ACTIVEJOB_TUBE = "splat.activejob"

    # Every pipeline tube, in display order. (INGEST_TUBES, used for the single
    # backlog number, intentionally omits logs; this is the full per-tube view.)
    ALL_TUBES = [
      EVENTS_TUBE, TRANSACTIONS_TUBE, LOGS_TUBE, CHECKINS_TUBE,
      FORWARD_TUBE, ACTIVEJOB_TUBE, MAINTENANCE_TUBE
    ].freeze

    # TTR covers one full message round-trip (AR write into the cluster DB
    # plus any per-row work). With dictionary-compressed inserts and no
    # secondary cold-tier fan-out, processing is well under a second;
    # 120s leaves headroom before tuber re-releases the message.
    DEFAULT_TTR = 120
    DEFAULT_PRI = 1024

    # A dead socket: tuber was restarted or bounced under us. The tuber gem
    # reconnects inside the command, then retries it if it's safe to repeat
    # (stats, reserve) or re-raises the socket error if it isn't (put, delete,
    # release, bury, touch: the first send's fate is unknown). With a tuber
    # after 0.30.0 a consumer's connection has a session, which keeps its jobs
    # over the reconnect, so there it repeats a delete or touch for a job it
    # still holds, and waits as long as it takes to say so. Anything else gives
    # up with NotConnected when tuber stays down, and the client reconnects by
    # itself on the first command after tuber is back. TubeConsumer keys off
    # this list to rebuild its connection, and #with_producer to try again.
    #
    # ETIMEDOUT is how a socket fails when tuber's host vanished without
    # closing it: the gem's TCP keepalive (on by default since 0.8) gives up
    # on it after about a minute. A put on that socket re-raises it after
    # reconnecting, like any other socket error on a put. (IO::TimeoutError,
    # from a read_timeout, is an IOError.)
    CONNECTION_ERRORS = [
      ::Tuber::NotConnected, Errno::ECONNREFUSED, Errno::ECONNRESET,
      Errno::EPIPE, Errno::ETIMEDOUT, EOFError, IOError, SocketError
    ].freeze

    # Tuber is up and refusing every job: its memory or storage is full, it's
    # draining, or (0.28 and older) its disk failed. Not spooled, as a dead
    # socket is: the spool is for a tuber that can't be reached. A full one
    # means the workers have been down or stuck for a long time, and the spool
    # is emptied by one of them, so spooling would put the loss off and hide
    # it. Ingest answers 503 instead (Health.tuber_refused).
    REFUSAL_ERRORS = [
      ::Tuber::OutOfMemoryError, ::Tuber::OutOfStorageError,
      ::Tuber::DrainingError, ::Tuber::InternalError
    ].freeze

    class << self
      def address
        ENV.fetch("TUBER_URL", "localhost:11330")
      end

      # The one client every thread in the process puts and reads stats with.
      # Each put reaches its own tube whatever the other threads are using, and
      # the threads take turns (gem 0.21). Consumers need one each
      # (#consumer_client), as a reserve keeps the connection until a job
      # arrives.
      def producer
        @producer ||= ::Tuber.new(address)
      end

      # Closes the client, before a fork: each process needs its own. Not for a
      # dropped connection, which it heals by itself: the other threads are
      # using it.
      def reset_producer!
        @producer&.close
      rescue
        # Closing a dead socket can itself raise; we only care that it's gone.
      ensure
        @producer = nil
      end

      # Run a block against the producer, and once more if the connection turns
      # out to be dead. Lets producers (web ingest puts, the scheduler,
      # ActiveJob enqueues) transparently survive tuber restarting: one clean
      # retry on the connection the client has made since, then the error
      # propagates to the caller. Fail-fast, not a blocking wait — a web request
      # must not hang on a down queue.
      def with_producer
        tries = 0
        begin
          yield producer
        rescue *CONNECTION_ERRORS
          tries += 1
          retry if tries < 2
          raise
        end
      end

      # con: / idp: are tuber server extensions (per-key concurrency cap +
      # idempotency suppression). Tuber rejects unknown opts on vanilla
      # beanstalkd, so callers omit them unless they want the behavior.
      def put(tube_name, payload, ttr: DEFAULT_TTR, pri: DEFAULT_PRI, delay: 0, con: nil, idp: nil)
        opts = {ttr: ttr, pri: pri, delay: delay}
        opts[:con] = con unless con.nil?
        opts[:idp] = idp unless idp.nil?
        with_producer do |conn|
          conn.tubes[tube_name].put(JSON.generate(payload), **opts)
        end
      end

      # Many jobs onto one tube, in order, with the defaults #put uses. A tuber
      # with put-batch (0.18+) takes up to 1000 of them in one round trip; an
      # older one gets a put per job from the gem, as #put would send them.
      #
      # The first job tuber refuses stops the call and raises what #put would.
      # A body over tuber's max-job-size raises JobTooBigError before any job
      # is sent. A dropped socket is ridden out by #with_producer, which
      # resends only the jobs that didn't get in: the gem's
      # ::Tuber::PutBatchFailure says how many did. The put-batch whose reply
      # was lost is in doubt and goes again with the rest, so a job can go in
      # twice, but none is lost.
      #
      # Whatever it raises is a ::Tuber::PutBatchFailure whose #inserted holds
      # the results of every job of the call that got in, resent ones included.
      def put_batch(tube_name, payloads)
        opts = {ttr: DEFAULT_TTR, pri: DEFAULT_PRI, delay: 0}
        jobs = payloads.map { [JSON.generate(it), opts] }
        results = []
        with_producer do |conn|
          results.concat(conn.tubes[tube_name].put_batch(jobs.drop(results.size)))
        rescue ::Tuber::PutBatchFailure => e
          results.concat(e.inserted)
          raise
        end
        results
      rescue *CONNECTION_ERRORS, ::Tuber::PutBatchFailure => e
        # The gem's #inserted covers only the attempt that raised, and an error
        # it didn't tag (a first client that couldn't connect) sent nothing.
        ::Tuber::PutBatchFailure.tag(e, results.to_a.dup, e.is_a?(::Tuber::PutBatchFailure) ? e.in_doubt : 0)
        raise
      end

      # Consumers WATCH tubes; producers USE them. Keeping the consumer on its
      # own connection avoids leaking watched-tube state into web threads.
      def consumer_client(session: nil)
        ::Tuber.new(address, session: session)
      end

      # Cheap liveness probe for the web chrome: distinguishes "tuber is up with
      # 0 jobs" (healthy) from "tuber is unreachable" — which queue_depth also
      # reports as 0, making a down queue look healthy. A stats call that answers
      # means up; a tube not created yet still counts as up; a connection error
      # means down.
      def reachable?
        with_producer { |conn| conn.tubes[EVENTS_TUBE].stats }
        true
      rescue ::Tuber::NotFoundError
        true
      rescue
        false
      end

      # Pending jobs across the ingest pipeline. Used by the health endpoint
      # and the layout chrome to show backlog at a glance.
      INGEST_TUBES = [
        EVENTS_TUBE, TRANSACTIONS_TUBE, CHECKINS_TUBE, FORWARD_TUBE,
        MAINTENANCE_TUBE, ACTIVEJOB_TUBE
      ].freeze

      def queue_depth
        with_producer do |conn|
          INGEST_TUBES.sum do |name|
            conn.tubes[name].stats.current_jobs_ready.to_i
          rescue ::Tuber::NotFoundError
            0
          end
        end
      rescue
        0
      end

      # Per-tube backlog for the settings page + MCP get_status. Fetched live —
      # tuber stats are in-memory, so there's nothing to gain from the 15-min
      # snapshot. A tube tuber hasn't created yet reports zeros; an unreachable
      # tuber yields {} rather than raising into the request path.
      def queue_depths
        with_producer do |conn|
          ALL_TUBES.to_h do |name|
            s = conn.tubes[name].stats
            [name, {ready: s.current_jobs_ready.to_i, reserved: s.current_jobs_reserved.to_i,
                    buried: s.current_jobs_buried.to_i, delayed: s.current_jobs_delayed.to_i}]
          rescue ::Tuber::NotFoundError
            [name, {ready: 0, reserved: 0, buried: 0, delayed: 0}]
          end
        end
      rescue => e
        Rails.logger.warn("Ingest::Tuber.queue_depths failed: #{e.class}: #{e.message}")
        {}
      end
    end
  end
end
