require "minitest/autorun"
require "logger"
require "telegram/bot"
require "fileutils"
require "json"
require "tempfile"
require "tmpdir"
require "webrick"

SILENT = Logger.new(IO::NULL)

# Stands in for StatusMessage.
class FakeStatus
  attr_reader :texts, :cleared

  def initialize = @texts = []
  def show(text) = @texts << text
  alias finish show
  def clear = @cleared = true
end
