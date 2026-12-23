require_relative "test_helper"
require_relative "../lib/okuripetti/devices"
require_relative "../lib/okuripetti/keyboard"

class KeyboardTest < Minitest::Test
  def rows(*devices)
    devices = devices.map { |owner, label| OkuriPetti::Devices::Device.new(id: label.downcase, label: label, tailscale_name: "x", owner: owner) }
    OkuriPetti::Keyboard.devices(devices, "to:").map { |row| row.map { |button| button[:text] } }
  end

  def test_each_owner_has_a_heading
    assert_equal [["Anu"], ["📱 Phone", "📽 Beamer"], ["Binu"], ["📱 Tablet"]],
                 rows(["Anu", "📱 Phone"], ["Anu", "📽 Beamer"], ["Binu", "📱 Tablet"])
  end

  def test_the_heading_has_a_color_and_no_device
    device = OkuriPetti::Devices::Device.new(id: "tv", label: "TV", tailscale_name: "x", owner: "Anu")
    assert_equal [[{ text: "Anu", callback_data: "owner", style: "primary" }], [{ text: "TV", callback_data: "to:tv" }]],
                 OkuriPetti::Keyboard.devices([device], "to:")
  end

  def test_a_long_name_gets_its_own_row
    assert_equal [["Anu"], ["TV", "iPad", "PC"], ["A very long device name"], ["Tab"]],
                 rows(%w[Anu TV], %w[Anu iPad], %w[Anu PC], ["Anu", "A very long device name"], %w[Anu Tab])
  end

  def test_devices_without_an_owner_come_first
    assert_equal [["TV"], ["PC"], ["Anu"], ["iPad"]], rows(%w[Anu iPad], [nil, "TV"], [nil, "PC"])
  end

  def test_the_message_is_wide_only_for_a_shared_row
    wide = "a\n#{OkuriPetti::Keyboard::WIDE}\nb\n\nc"
    assert_equal wide, OkuriPetti::Keyboard.widen("a\n\nb\n\nc", [[1, 2], [3]])
    assert_equal "a\n\nb", OkuriPetti::Keyboard.widen("a\n\nb", [[1], [2]])
    assert_equal "a\n\nb", OkuriPetti::Keyboard.widen("a\n\nb", nil)
  end
end
