require "yaml"

module OkuriPetti
  # The values from settings.yaml. The file is read again every time, so a change needs no
  # restart. A wrong value must not stop a job, so then we use the default.
  class Settings
    DEFAULTS = {
      "keep_error_seconds" => 20, "keep_result_seconds" => 60, "keep_list_seconds" => 120,
      "keep_delivered_hours" => 6, "keep_failed_hours" => 24,
      "blank_lines_between_owners" => 1, "blank_lines_between_devices" => 0
    }.freeze

    def initialize(path, logger:)
      @path = path
      @logger = logger
    end

    # kind: :error, :result or :list
    def keep_seconds(kind) = number("keep_#{kind}_seconds", Numeric)

    # kind: :delivered or :failed
    def keep_hours(kind) = number("keep_#{kind}_hours", Numeric)

    # kind: :owners or :devices
    def blank_lines(kind) = number("blank_lines_between_#{kind}", Integer, 0..5)

    private

    def number(name, type, range = 0..)
      value = read[name]
      return value if value.is_a?(type) && range.cover?(value)

      @logger.warn("settings.yaml: #{name} has a wrong value, using #{DEFAULTS[name]}") unless value.nil?
      DEFAULTS.fetch(name)
    end

    def read
      values = YAML.safe_load_file(@path)
      values.is_a?(Hash) ? values : {}
    rescue Psych::Exception, SystemCallError => e
      @logger.warn("Cannot read settings.yaml (#{e.class}), using the defaults")
      {}
    end
  end
end
