# syntax=docker/dockerfile:1
# check=error=true

# This Dockerfile is designed for production, not development. Built into an image by
# .github/workflows/build.yml and run via Docker Compose (see README), or build'n'run by hand:
# docker build -t splat .
# docker run -d -p 80:80 -e RAILS_MASTER_KEY=<value from config/master.key> --name splat splat

# For a containerized dev environment, see Dev Containers: https://guides.rubyonrails.org/getting_started_with_devcontainer.html

# Make sure RUBY_VERSION matches the Ruby version in .ruby-version
ARG RUBY_VERSION=4.1.0
# Our own build of the official image, which doesn't exist yet for 4.1.0. See
# docker/ruby/Dockerfile. Back to docker.io/library/ruby once it does.
FROM ghcr.io/dkam/ruby:$RUBY_VERSION-slim AS base

LABEL org.opencontainers.image.source=https://github.com/dkam/splat

# Rails app lives here
WORKDIR /rails

# Install base packages. zstd is used by Compression::DictTrainingJob (zstd --train).
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y curl libjemalloc2 sqlite3 zstd && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives && \
    ln -s /usr/lib/$(uname -m)-linux-gnu/libjemalloc.so.2 /usr/local/lib/libjemalloc.so

# Set production environment variables and enable jemalloc for reduced memory usage and latency.
ENV RAILS_ENV="production" \
    BUNDLE_DEPLOYMENT="1" \
    BUNDLE_PATH="/usr/local/bundle" \
    BUNDLE_WITHOUT="development" \
    LD_PRELOAD="/usr/local/lib/libjemalloc.so"

# Throw-away build stage to reduce size of final image
FROM base AS build

# Install packages needed to build gems
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y build-essential git libyaml-dev pkg-config && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

# Install application gems
COPY Gemfile Gemfile.lock vendor ./

RUN bundle install && \
    rm -rf ~/.bundle/ "${BUNDLE_PATH}"/ruby/*/cache "${BUNDLE_PATH}"/ruby/*/bundler/gems/*/.git && \
    bundle exec bootsnap precompile --gemfile

# Copy application code
COPY . .

# The commit this image was built from, read at boot by
# config/initializers/revision.rb. Declared here rather than at the top because
# an ARG is only in scope for the stage that declares it — put it before the
# FROM and the --build-arg would be silently ignored, which is the failure mode
# where every deploy reports "unknown" and nobody notices for a month.
ARG GIT_SHA=unknown
RUN echo "${GIT_SHA}" > VERSION

# Precompile bootsnap code for faster boot times
RUN bundle exec bootsnap precompile app/ lib/

# Precompiling assets for production without requiring secret RAILS_MASTER_KEY.
# SECRET_KEY_BASE_DUMMY is Rails' own signal for "this boot will never serve a
# request"; config/application.rb waives its SECRET_KEY_BASE requirement on it.
RUN SECRET_KEY_BASE_DUMMY=1 ./bin/rails assets:precompile

# Final stage for app image
FROM base

# Run and own only the runtime files as a non-root user for security
RUN groupadd --system --gid 1000 rails && \
    useradd rails --uid 1000 --gid 1000 --create-home --shell /bin/bash
USER 1000:1000

# Copy built artifacts: gems, application
COPY --chown=rails:rails --from=build "${BUNDLE_PATH}" "${BUNDLE_PATH}"
COPY --chown=rails:rails --from=build /rails /rails

# Entrypoint prepares the database.
ENTRYPOINT ["/rails/bin/docker-entrypoint"]

# Start server via Thruster by default, this can be overwritten at runtime
EXPOSE 80
CMD ["./bin/thrust", "./bin/rails", "server"]

# Label the image with its release and commit, so `docker inspect` on a host
# says what is running. Both ARGs are declared again here because an ARG only
# reaches the stage that declares it, and they come last because a new value
# invalidates the cache of every layer after it.
ARG VERSION=unknown
ARG GIT_SHA=unknown
LABEL org.opencontainers.image.version=$VERSION \
      org.opencontainers.image.revision=$GIT_SHA
