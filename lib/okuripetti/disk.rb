require "open3"
require_relative "formats"

module OkuriPetti
  # Checks the free space before a download.
  class Disk
    class NotEnoughSpace < StandardError; end

    MARGIN = 1.1 # file size + 10%

    # paths: folders on every disk that the file will use up. With Docker Desktop the
    # volume is inside a virtual disk, which can promise more than the real disk has.
    def initialize(paths)
      @paths = paths
    end

    def check(size)
      need = (size * MARGIN).ceil
      have = free
      return if have >= need

      raise NotEnoughSpace, Formats.error(:not_enough_space, need: Disk.human(need), have: Disk.human(have))
    end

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

    def free_at(path)
      output, status = Open3.capture2("df", "--output=avail", "-B1", path)
      raise "df failed for #{path}" unless status.success?

      output.lines.last.to_i
    end
  end
end
