require_relative "test_helper"
require_relative "../lib/okuripetti/settings"

class SettingsTest < Minitest::Test
  def keep(text)
    Tempfile.create("settings") do |file|
      file.write(text)
      file.flush
      settings = OkuriPetti::Settings.new(file.path, logger: SILENT)
      [settings.keep_seconds(:error), settings.keep_seconds(:result)]
    end
  end

  def test_values_and_defaults
    assert_equal [5, 0], keep("keep_error_seconds: 5\nkeep_result_seconds: 0\n")
    assert_equal [5, 60], keep("keep_error_seconds: 5\n")
    ["", "keep_error_seconds: soon\nkeep_result_seconds: -1", "keep: [", "- 1"].each { |text| assert_equal [20, 60], keep(text) }
  end

  def test_blank_lines
    Tempfile.create("settings") do |file|
      file.write("blank_lines_between_owners: 0\nblank_lines_between_devices: 1.5\n")
      file.flush
      settings = OkuriPetti::Settings.new(file.path, logger: SILENT)
      assert_equal [0, 0], [settings.blank_lines(:owners), settings.blank_lines(:devices)]
    end
  end

  def test_hours
    Tempfile.create("settings") do |file|
      file.write("keep_delivered_hours: 0.5\n")
      file.flush
      settings = OkuriPetti::Settings.new(file.path, logger: SILENT)
      assert_equal [0.5, 24], [settings.keep_hours(:delivered), settings.keep_hours(:failed)]
    end
  end

  def test_missing_file
    assert_equal 20, OkuriPetti::Settings.new("/nowhere", logger: SILENT).keep_seconds(:error)
  end

  def test_the_file_of_the_project
    path = File.join(__dir__, "..", "settings.yaml")
    assert_equal OkuriPetti::Settings::DEFAULTS.keys, YAML.safe_load_file(path).keys
  end
end
