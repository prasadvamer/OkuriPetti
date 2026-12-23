require "yaml"
require_relative "formats"

module OkuriPetti
  # The devices from devices.yaml. The file is read again every time, so a change
  # needs no restart.
  class Devices
    class Error < StandardError; end

    # owner_id: the Telegram user id of the owner, or nil when it is not known.
    Device = Data.define(:id, :label, :tailscale_name, :owner, :owner_id) do
      def initialize(owner: nil, owner_id: nil, **others) = super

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
      yaml = YAML.safe_load_file(@path)
      entries = yaml&.fetch("devices", nil)
      raise Error, Formats.error(:no_devices) unless entries.is_a?(Array) && entries.any?

      owner_ids = ids(yaml["owners"])
      devices = entries.map { |entry| build(entry, owner_ids) }
      raise Error, Formats.error(:same_id) if devices.uniq(&:id).size != devices.size

      groups = devices.group_by(&:owner)
      [*groups.except(nil).values, *groups[nil]].flatten
    rescue Psych::Exception, Errno::ENOENT, NoMethodError, TypeError
      raise Error, Formats.error(:bad_yaml)
    end

    def find(id) = all.find { |device| device.id == id }

    private

    # { "Anu" => 123456789 }. A wrong or missing id only means that this owner cannot cancel
    # what others send, so it is no error.
    def ids(owners)
      return {} unless owners.is_a?(Hash)

      owners.to_h { |name, id| [name.to_s.strip, Integer(id.to_s, 10, exception: false)] }
    end

    def build(entry, owner_ids)
      raise Error, Formats.error(:bad_device) unless entry.is_a?(Hash)

      id, label, name, owner = entry.values_at("id", "label", "tailscale_name", "owner").map { |value| value.to_s.strip }
      raise Error, Formats.error(:bad_id, id: id.inspect) unless id.match?(ID)
      raise Error, Formats.error(:no_tailscale_name, id: id) if name.empty?

      Device.new(id: id, label: label.empty? ? id : label, tailscale_name: name, owner: owner.empty? ? nil : owner,
                 owner_id: (owner_ids[owner] unless owner.empty?))
    end
  end
end
