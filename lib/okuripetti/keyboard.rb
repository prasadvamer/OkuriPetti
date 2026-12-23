require_relative "formats"

module OkuriPetti
  # The buttons for the devices. Telegram makes a message only as wide as its text, its buttons
  # get the same width, and it cuts a name that is too long for its button.
  module Keyboard
    ROW = 34 # characters that fit into one row on a phone, in a message made wide
    # An empty line that makes the message wide. Telegram ignores spaces at the end of a line,
    # but the last character here is no space, it only looks like one.
    WIDE = "#{"\u2003" * 16}\u2800".freeze

    OWNER = "owner".freeze # the data of a button that does nothing
    OWNER_STYLE = "primary".freeze # blue. Telegram also knows "success" (green) and "danger" (red).

    module_function

    # A colored row with the name of each owner, and the devices below it. They share a row when
    # their names fit. A device without an owner has a row of its own, before all owners, so
    # that it does not look like one of theirs.
    # prefix: of the button data.
    def devices(devices, prefix)
      owned, others = devices.partition(&:owner)
      others.map { |device| [button(device, prefix)] } +
        owned.group_by(&:owner).flat_map do |owner, group|
          [[{ text: Formats.text("buttons.owner", owner: owner), callback_data: OWNER, style: OWNER_STYLE }],
           *rows(group).map { |row| row.map { |device| button(device, prefix) } }]
        end
    end

    def button(device, prefix) = { text: device.label, callback_data: prefix + device.id }

    # Makes room for two buttons next to each other: the first empty line gets wide.
    def widen(text, buttons)
      return text unless buttons.is_a?(Array) && buttons.any? { |row| row.size > 1 }

      text.sub("\n\n", "\n#{WIDE}\n")
    end

    def rows(devices)
      devices.each_with_object([]) do |device, rows|
        rows.last && fit?([*rows.last, device]) ? rows.last << device : rows << [device]
      end
    end

    # All buttons of a row have the same width. One character each is for the edges.
    def fit?(row) = row.all? { |device| device.label.grapheme_clusters.size <= (ROW / row.size) - 1 }
  end
end
