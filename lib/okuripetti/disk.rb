require "open3"
require_relative "formats"

module OkuriPetti
  # Checks the free space before a download.
  class Disk
    class NotEnoughSpace < StandardError; end

    MARGIN = 1.1 # file size + 10%

    # The space for a running download. used: the bytes that are already on the disk.
    Space = Struct.new(:size, :used) do
      def missing = [size - used, 0].max
    end

    # paths: folders on every disk that the file will use up. With Docker Desktop the
    # volume is inside a virtual disk, which can promise more than the real disk has.
    # background: tells how many bytes come from downloads that are in no job any more. It gets
    # the file that needs space, or nil.
    def initialize(paths, background: ->(_file) { 0 })
      @paths = paths
      @background = background
      @spaces = []
      @lock = Mutex.new
    end

    # Keeps the space for a download while the block runs, so that the others cannot promise it
    # to their files too. The block gets a Space. size: nil when nobody knows it.
    def reserve(size, file: nil)
      space = Space.new(size ? (size * MARGIN).ceil : 0, 0)
      @lock.synchronize do
        have = left(file)
        if size && have < space.size
          raise NotEnoughSpace, Formats.error(:not_enough_space, need: Disk.human(space.size), have: Disk.human([have, 0].max))
        end

        @spaces << space
      end
      yield space
    ensure
      @lock.synchronize { @spaces.delete_if { |other| other.equal?(space) } }
    end

    # What is left when all running downloads have ended.
    def available = @lock.synchronize { left }

    def free = @paths.map { |path| free_at(path) }.min

    def self.human(bytes)
      return "#{bytes} B" if bytes < 1000

      unit = %w[kB MB GB TB].find { (bytes /= 1000.0) < 1000 } || "TB"
      format(bytes < 10 ? "%.1f %s" : "%.0f %s", bytes, unit)
    end

    # The name as the chat shows it. Telegram moves a long name without spaces to the next line
    # as a whole. With an invisible space after each _ . and - it can break there. Only for
    # messages, never for a path.
    def self.name(file) = file.name.gsub(/[_.-]+(?=.)/) { |mark| "#{mark}\u200B" }

    # "a.zip (5.0 MB)"
    def self.title(file) = [name(file), file.size && "(#{human(file.size)})"].compact.join(" ")

    private

    def left(file = nil) = free - @spaces.sum(&:missing) - @background.call(file)

    def free_at(path)
      output, status = Open3.capture2("df", "--output=avail", "-B1", path)
      raise "df failed for #{path}" unless status.success?

      output.lines.last.to_i
    end
  end
end
