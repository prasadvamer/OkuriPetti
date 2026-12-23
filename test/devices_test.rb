require_relative "test_helper"
require_relative "../lib/okuripetti/devices"

class DevicesTest < Minitest::Test
  def devices(owners)
    Tempfile.create("devices") do |file|
      file.write("devices:\n  - {id: a, tailscale_name: a, owner: Anu}\n  - {id: b, tailscale_name: b, owner: Binu}\n  - {id: c, tailscale_name: c}\n#{owners}")
      file.flush
      OkuriPetti::Devices.new(file.path).all.map(&:owner_id)
    end
  end

  def test_the_ids_of_the_owners
    assert_equal [11, 22, nil], devices("owners:\n  Anu: 11\n  Binu: \"22\"\n  Other: 33\n")
  end

  def test_missing_or_wrong_ids_are_no_error
    ["", "owners:\n", "owners: x\n", "owners: [Anu, 11]\n", "owners:\n  Anu:\n  Binu: me\n"].each do |owners|
      assert_equal [nil, nil, nil], devices(owners), owners
    end
  end

  def test_the_example
    assert_equal [123_456_789], OkuriPetti::Devices.new(File.expand_path("../devices.example.yaml", __dir__)).all.map(&:owner_id)
  end
end
