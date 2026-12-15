# frozen_string_literal: true

module Ingest
  # Drains a tube whose bodies look like `{ "class": "Foo::BarJob", "args": [...] }`,
  # instantiates the class, and calls `#perform(*args)`. Used for the
  # splat.maintenance tube where the scheduler pushes recurring jobs.
  class DispatchConsumer < TubeConsumer
    def initialize(tube:, batch_size: 10)
      super
    end

    private

    # Without a session, which would keep this worker's job for it after its
    # connection drops, until the job's TTR runs out: hours, for data_retention.
    # A deploy kills a worker that's partway through one, and since the jobs
    # share a con: key, nothing else on the tube could start until then. Without
    # one the job goes back at once. The cost is that it also goes back when
    # tuber restarts, but the worker carries on, and its delete at the end
    # still removes it.
    def new_client = Tuber.consumer_client(session: false)

    def process_batch(jobs)
      jobs.each do |job|
        klass_name = nil
        body = JSON.parse(job.body)
        klass_name = body["class"]
        JobReport.run(job, body) { dispatch(body) }
        job.delete
      rescue ::Tuber::NotFoundError
        nil
      rescue => e
        log_exception("[#{self.class.name}] #{klass_name || "?"} failed", e)
        safe_finalize(job, :retry, e)
      end
    end
  end
end
