require "yaml"

module OkuriPetti
  # The texts from message_formats.yml, which explains how they are written. The file is read
  # again after every change. A mistake in it must not stop a job, so then we go on with the
  # text that worked before.
  class Formats
    PATH = File.expand_path("../../message_formats.yml", __dir__)
    PART = /\[([^\[\]]*)\]|\{(\w+)\}/
    VALUE = /\{(\w+)\}/

    class << self
      # Every part of the bot uses the same file.
      def use(path, logger: nil) = @main = new(path, logger: logger)

      def text(key, **values) = (@main || use(PATH)).text(key, **values)

      def error(key, **values) = text("errors.#{key}", **values)
    end

    def initialize(path, logger: nil)
      @path = path
      @logger = logger
      @formats = {} # "files.head" => text
      @told = {} # mistakes that are already in the log
      @lock = Mutex.new
    end

    # key: like "files.head". values: nil for a value that is not known.
    def text(key, **values)
      format = @lock.synchronize { read[key] }
      warn_once("#{key} is missing") unless format
      text = format ? fill(key, format, values) : ""
      text.empty? ? plain(key, values) : text
    end

    private

    # The values are put in only once, so a file name with {} or [] stays as it is.
    def fill(key, format, values)
      format.gsub(PART) do |part|
        inside, name = $1, $2
        next value(key, name, values) if name

        names = inside.scan(VALUE).flatten
        next part if names.empty? # just brackets
        next "" if names.any? { |other| values.key?(other.to_sym) && values[other.to_sym].nil? }

        inside.gsub(VALUE) { value(key, $1, values) }
      end.sub(/\A\n+/, "").rstrip
    end

    # A wrong name stays visible, so that the mistake is easy to find.
    def value(key, name, values)
      return values[name.to_sym].to_s if values.key?(name.to_sym)

      warn_once("#{key} does not know {#{name}}")
      "{#{name}}"
    end

    # Only when the text was never there: "Download failed", and then what we know.
    def plain(key, values)
      [key.split(".").last.tr("_", " ").capitalize, *values.values_at(:title, :file, :device, :error).compact].join("\n")
    end

    def read
      changed_at = File.mtime(@path)
      return @formats if changed_at == @changed_at

      @told.clear
      load
      @changed_at = changed_at # at the end, because a cancel can stop this at any point
      @formats
    rescue SystemCallError => e
      warn_once("cannot read it (#{e.class})")
      @formats
    end

    def load
      formats = YAML.safe_load_file(@path)
      return warn_once("it has no texts") unless formats.is_a?(Hash)

      found = flat(formats)
      (@formats.keys - found.keys).each { |key| warn_once("#{key} is missing, using the old text") }
      @formats = @formats.merge(found)
    rescue Psych::Exception => e
      warn_once("cannot read it (#{e.is_a?(Psych::SyntaxError) ? "line #{e.line}: #{e.problem}" : e.class})")
    end

    # { "files" => { "head" => "x" } } becomes { "files.head" => "x" }
    def flat(formats, prefix = "")
      formats.each_with_object({}) do |(name, value), found|
        key = "#{prefix}#{name}"
        case value
        when Hash then found.merge!(flat(value, "#{key}."))
        when String then value.strip.empty? ? warn_once("#{key} is empty") : found[key] = value
        when Numeric then found[key] = value.to_s
        else warn_once("#{key} is not a text, put it in quotes")
        end
      end
    end

    def warn_once(text)
      return if @told[text]

      @told[text] = true
      @logger&.warn("message_formats.yml: #{text}")
    end
  end
end
