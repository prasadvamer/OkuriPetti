require "yaml"
require_relative "formats"

module OkuriPetti
  # The devices from devices.yaml. The file is read again every time, so a change
  # needs no restart.
  class Devices
    class Error < StandardError; end

    Device = Data.define(:id, :label, :tailscale_name, :owner) do
      def initialize(owner: nil, **others) = super

      # Two owners can use the same label, so the name of a device has both.
      def title = Formats.text("device_name", owner: owner, label: label)

      # The same for every entry of the same device.
      def address = tailscale_name.downcase
    end
    ID = /\A[a-zA-Z0-9_-]{1,30}\z/ # goes into the button data, where Telegram allows 64 bytes

    def initialize(path)
      @path = path
    end

    # The devices of one owner come together, in the order of the file. Those without an
    # owner come last.
    def all
      entries = YAML.safe_load_file(@path)&.fetch("devices", nil)
      raise Error, Formats.error(:no_devices) unless entries.is_a?(Array) && entries.any?

      devices = entries.map { |entry| build(entry) }
      raise Error, Formats.error(:same_id) if devices.uniq(&:id).size != devices.size

      groups = devices.group_by(&:owner)
      [*groups.except(nil).values, *groups[nil]].flatten
    rescue Psych::Exception, Errno::ENOENT, NoMethodError, TypeError
      raise Error, Formats.error(:bad_yaml)
    end

    def find(id) = all.find { |device| device.id == id }

    private

    def build(entry)
      raise Error, Formats.error(:bad_device) unless entry.is_a?(Hash)

      id, label, name, owner = entry.values_at("id", "label", "tailscale_name", "owner").map { |value| value.to_s.strip }
      raise Error, Formats.error(:bad_id, id: id.inspect) unless id.match?(ID)
      raise Error, Formats.error(:no_tailscale_name, id: id) if name.empty?

      Device.new(id: id, label: label.empty? ? id : label, tailscale_name: name, owner: owner.empty? ? nil : owner)
    end
  end
end
