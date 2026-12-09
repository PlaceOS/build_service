require "spec"

# Helper methods for testing controllers (curl, with_server, context)
require "action-controller/spec_helper"

{"./build.db", "./build.db-wal", "./build.db-shm"}.each { |file| File.delete?(file) }

# Your application config
# If you have a testing environment, replace this with a test config file
require "../src/config"

PlaceOS::Api.task_runner.start

# Runs the block with a task runner that is never started, so tasks queued in
# the block stay pending. Specs asserting on pending tasks would otherwise race
# the real runner, which picks a task up within ~100ms of it being queued.
def with_paused_task_runner(&)
  original = PlaceOS::Api.task_runner
  PlaceOS::Api.task_runner = PlaceOS::Api::TaskRunner.new(1)
  begin
    yield
  ensure
    PlaceOS::Api.task_runner = original
  end
end
