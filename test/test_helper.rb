require "minitest/autorun"
require "logger"
require "telegram/bot"
require "fileutils"
require "json"
require "tempfile"
require "tmpdir"
require "webrick"
require_relative "../lib/okuripetti/formats"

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

# Without the invisible spaces in the names of files, see Disk.name.
def visible(text) = text.delete("\u200B")

# Stands in for StatusMessage.
class FakeStatus
  attr_reader :texts, :keep, :buttons, :message_id, :chat_id

  def initialize(message_id = nil, chat_id: 1)
    @chat_id = chat_id
    @texts = []
    @message_id = message_id
  end

  def show(text, buttons: nil)
    @buttons = buttons
    @texts << visible(text)
  end

  # removed: how many messages were taken away.
  def removed = @removed.to_i
  def start_over = @removed = removed + 1

  def finish(text, keep: :error)
    @keep = keep
    show(text)
  end
end
