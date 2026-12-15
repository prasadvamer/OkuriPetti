require "minitest/autorun"
require "logger"
require "telegram/bot"
require "fileutils"
require "json"
require "tempfile"
require "tmpdir"
require "webrick"

SILENT = Logger.new(IO::NULL)

# Waits for something that happens in another thread.
def wait_until
  200.times { (value = yield) ? (return value) : sleep(0.02) }
  flunk "waited too long"
end

# Stands in for Settings.
module NoWaiting
  def self.keep_seconds(_kind) = 0
  def self.keep_hours(kind) = kind == :delivered ? 6 : 24
end

# Stands in for StatusMessage.
class FakeStatus
  attr_reader :texts, :keep

  def initialize = @texts = []
  def show(text) = @texts << text

  def finish(text, keep: :error)
    @keep = keep
    show(text)
  end
end
