# frozen_string_literal: true

module Ingest
  # Jobs tuber couldn't take, kept on disk until it can. An SDK drops an
  # envelope after a 5xx rather than sending it again, so with tuber down the
  # only way not to lose it is to keep it here: the ingest endpoints answer 200
  # once a job is spooled, and 503 only when the spool can't take it either.
  #
  # One file per job, in storage/spool on the volume the web and worker
  # containers share; Ingest::SpoolReplayer, in the worker, puts them back in
  # order once tuber answers, in batches (REPLAY_BATCH). Bounded by
  # SPLAT_SPOOL_MAX_MB (default 1024), so a long outage can't fill the disk the
  # databases live on; 0 turns spooling off.
  #
  # Replay is at least once: a worker that dies, or a socket that drops,
  # between tuber taking a batch and its files going sends that batch again.
  # Events are unique on event_id; a transaction or log could land twice.
  module Spool
    # No room: past the cap, or the disk refused the write.
    class Full < StandardError; end

    SUFFIX = ".job"

    # The cap is checked against a running tally rather than a walk of the
    # directory on every write, which an outage would make slow just when
    # writes are most frequent. Recounted from disk this often, since other
    # processes write and the replayer removes.
    RECOUNT_INTERVAL = 10

    MUTEX = Mutex.new

    # Replay reads the spool this many jobs (or about this many bytes) at a
    # time, and puts each tube's share of them in one Tuber.put_batch: one
    # round trip on a tuber with put-batch (0.18+), a put per job on an older
    # one. A socket dropping mid-batch removes the files of the jobs tuber
    # took, and keeps the rest for the next pass, the ones whose put-batch lost
    # its reply included: those, at most a window's worth, can go in twice.
    REPLAY_BATCH = 100
    REPLAY_BATCH_BYTES = 8.megabytes

    class << self
      attr_writer :dir, :max_bytes

      def dir
        Pathname(@dir || ENV.fetch("SPLAT_SPOOL_DIR") { Rails.root.join("storage", "spool").to_s })
      end

      def max_bytes
        @max_bytes || Integer(ENV.fetch("SPLAT_SPOOL_MAX_MB", "1024")) * 1.megabyte
      end

      # Queues the job, or spools it when tuber can't be reached: :queued or
      # :spooled. Raises Full when it can do neither, and what tuber raised
      # when it's up but refused the job (Tuber::REFUSAL_ERRORS), which isn't
      # spooled.
      def put(tube, payload)
        Tuber.put(tube, payload)
        :queued
      rescue *Tuber::CONNECTION_ERRORS
        write(tube, payload)
        :spooled
      end

      # Puts every spooled job back, oldest first within each tube, removing
      # each once tuber has it. Stops at the first sign tuber has gone again.
      # Returns how many went.
      def replay
        replayed = 0
        each_window do |paths|
          read(paths).group_by { it[:tube] }.each do |tube, jobs|
            replayed += replay_batch(tube, jobs)
          end
        end
        replayed
      rescue *Tuber::CONNECTION_ERRORS
        replayed
      end

      def stats
        sizes = files.filter_map { File.size?(it) }
        {jobs: sizes.size, bytes: sizes.sum}
      end

      private

      def write(tube, payload)
        body = JSON.generate({tube: tube, payload: payload})
        partial = nil
        MUTEX.synchronize do
          if tally + body.bytesize > max_bytes
            raise Full, "spool is full (#{max_bytes / 1.megabyte} MB, SPLAT_SPOOL_MAX_MB)"
          end

          dir.mkpath
          # Sorts by time; renamed into place whole, so the replayer never
          # reads half a file.
          name = "#{Time.now.utc.strftime("%Y%m%dT%H%M%S%6N")}-#{SecureRandom.hex(4)}"
          partial = dir.join("#{name}.partial")
          File.binwrite(partial, body)
          File.rename(partial, dir.join("#{name}#{SUFFIX}"))
          @tally += body.bytesize
        end
      rescue SystemCallError, IOError => e
        File.delete(partial) if partial && File.exist?(partial)
        raise Full, "spool can't be written: #{e.message}"
      end

      def files = dir.glob("*#{SUFFIX}").sort

      # Yields the spool's files, oldest first, REPLAY_BATCH at a time and no
      # more than REPLAY_BATCH_BYTES, unless one file is bigger on its own.
      def each_window
        window = []
        bytes = 0
        files.each do |path|
          size = File.size?(path) or next
          if window.any? && (window.size >= REPLAY_BATCH || bytes + size > REPLAY_BATCH_BYTES)
            yield window
            window = []
            bytes = 0
          end
          window << path
          bytes += size
        end
        yield window if window.any?
      end

      # The jobs in +paths+, as {path:, tube:, payload:}. A file that can't be
      # read as a job is dropped: it would fail every pass.
      def read(paths)
        paths.filter_map do |path|
          job = JSON.parse(File.binread(path))
          {path: path, tube: job.fetch("tube"), payload: job.fetch("payload")}
        rescue Errno::ENOENT
          nil
        rescue JSON::ParserError, KeyError => e
          drop(path, e)
          nil
        end
      end

      # Puts +jobs+ back on +tube+ in one put_batch, removing each file tuber
      # took. Returns how many it took.
      def replay_batch(tube, jobs)
        Tuber.put_batch(tube, jobs.map { it[:payload] })
        jobs.each { remove(it[:path]) }
        jobs.size
      rescue ::Tuber::JobTooBigError => e
        # Usually refused by the gem before any job was sent; a tuber that
        # doesn't report its max-job-size refuses it partway instead. Either
        # way, the jobs after the ones it took go one at a time, so the big
        # one can be dropped and the rest kept.
        taken = settle(jobs, e)
        taken + jobs.drop(taken).sum { replay_one(it) }
      rescue ::Tuber::PutBatchFailure => e
        # Out of memory or storage (tuber is up but full), or a connection the
        # producer couldn't ride out: stop here, and leave the rest for a later
        # pass. The jobs whose put-batch lost its reply keep their files too, so
        # they go again rather than risk being lost.
        settle(jobs, e)
        raise
      end

      def replay_one(job)
        Tuber.put(job[:tube], job[:payload])
        remove(job[:path])
        1
      rescue ::Tuber::JobTooBigError => e
        drop(job[:path], e)
        0
      end

      # Removes the files of the jobs tuber took before refusing one, and
      # returns how many that was.
      def settle(jobs, error)
        taken = error.inserted&.size.to_i
        jobs.first(taken).each { remove(it[:path]) }
        taken
      end

      # Refused every time it's tried, so kept it would hold up the rest.
      def drop(path, error)
        Rails.logger.warn("[Spool] dropped #{path.basename}: #{error.class} #{error.message}")
        remove(path)
      end

      def remove(path)
        File.delete(path)
      rescue Errno::ENOENT
        nil
      end

      def tally
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if @tallied_at.nil? || @tallied_dir != dir || now - @tallied_at > RECOUNT_INTERVAL
          @tally = stats[:bytes]
          @tallied_at = now
          @tallied_dir = dir
        end
        @tally
      end
    end
  end
end
