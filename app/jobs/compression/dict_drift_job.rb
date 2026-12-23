module Compression
  # Parent job that walks every known compressed segment and fans out one
  # DictTrainingJob per segment. Runs daily; the training jobs themselves are
  # gated by their own promotion threshold so most days end with zero
  # promotions.
  #
  # A segment is known if it has a dictionary, or if it's a table in the
  # training registry. Events and logs are seeded with a v1 dictionary, so they
  # are known either way; transactions and span trees have no seed (a dictionary
  # holds the text it was trained on, and that's one instance's SQL), so the
  # registry is what gets their first ones trained.
  class DictDriftJob
    def perform
      segments = (Compression::DictTrainingJob::REGISTRY.keys +
        Compression::IssuesEventsDict.distinct.pluck(:segment) +
        Compression::LogsDict.distinct.pluck(:segment) +
        Compression::TransactionsSpansDict.distinct.pluck(:segment)).uniq

      Rails.logger.info "[DictDriftJob] fanning out #{segments.size} segment(s)"
      segments.each do |segment|
        Ingest::Tuber.put(
          Ingest::Tuber::MAINTENANCE_TUBE,
          {"class" => "Compression::DictTrainingJob", "args" => [segment]},
          con: 1
        )
      end
    end
  end
end
