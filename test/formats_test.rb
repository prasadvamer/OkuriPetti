require_relative "test_helper"

class FormatsTest < Minitest::Test
  def setup
    @file = Tempfile.new("formats")
    @log = StringIO.new
    @formats = OkuriPetti::Formats.new(@file.path, logger: Logger.new(@log))
  end

  # The time of the file must change, also when the test is fast.
  def write(text)
    File.write(@file.path, text)
    File.utime(Time.now, Time.at(@time = @time.to_i + 1), @file.path)
  end

  def test_parts_in_brackets_go_away
    write("x: |\n  Down[ {percent}]: {done}[ / {total}]\n  {file}[\n\n  {question}]\n")
    assert_equal "Down 1%: 2 B / 3 B\na\n\nWhere?", @formats.text("x", percent: "1%", done: "2 B", total: "3 B", file: "a", question: "Where?")
    assert_equal "Down: 2 B\na", @formats.text("x", percent: nil, done: "2 B", total: nil, file: "a", question: nil)
  end

  def test_the_name_of_a_file_is_not_a_format
    write("x: '[a] {file}'")
    assert_equal "[a] [{file}] {s}\\1", @formats.text("x", file: "[{file}] {s}\\1")
  end

  def test_a_change_works_at_once_and_a_mistake_keeps_the_old_text
    write("files: {head: one}")
    assert_equal "one", @formats.text("files.head")
    write("files: {head: two}")
    assert_equal "two", @formats.text("files.head")
    ["files: {head: yes}", "files: {head: ''}", "files: {}", "files: [", "- a", ""].each do |text|
      write(text)
      assert_equal "two", @formats.text("files.head"), text
      assert_match "message_formats.yml", @log.string
      @log.truncate(0)
    end
    File.delete(@file.path)
    assert_equal "two", @formats.text("files.head")
  end

  def test_a_wrong_name_stays_visible
    write("x: 'a {fiel}'")
    2.times { assert_equal "a {fiel}", @formats.text("x", file: "b") }
    assert_equal 1, @log.string.scan("does not know {fiel}").size
  end

  def test_a_text_that_was_never_there
    write("y: a")
    assert_equal "Download failed\na.mkv", @formats.text("download_failed", file: "a.mkv", percent: nil)
  end

  def keys(hash, prefix = "") = hash.flat_map { |name, value| value.is_a?(Hash) ? keys(value, "#{prefix}#{name}.") : "#{prefix}#{name}" }

  def test_the_file_of_the_project
    formats = OkuriPetti::Formats.new(OkuriPetti::Formats::PATH, logger: Logger.new(@log))
    keys(YAML.safe_load_file(OkuriPetti::Formats::PATH)).each { |key| refute_empty formats.text(key) }
    assert_empty @log.string.lines.grep_v(/does not know/) # it got no values here
  end

  # The texts that no other test sees. When you change one of them in message_formats.yml,
  # change it here too. The other tests have the rest.
  def test_the_other_texts
    device = { device: "TV" }
    {
      "start.head" => "Send me any 📁 File or 🔗 Link",
      "commands.start.icon" => "👋", "commands.start.text" => "shows all commands",
      "commands.status.text" => "shows current file status",
      "commands.devices.icon" => "📱", "commands.devices.text" => "shows connected devices & status",
      "commands.retry.icon" => "🔁", "commands.retry.text" => "tries the last failed one again",
      ["more", { count: 5 }] => "… and 5 more",
      "buttons.cancel" => "🛑 Cancel", "buttons.yes_cancel" => "🛑 Yes, cancel", "buttons.no_cancel" => "🟢 No, keep it",
      "buttons.delete" => "🗑 Delete this file",
      "taps.ended" => "This one has already ended.", "taps.deleted" => "Deleted",
      "errors.unexpected" => "Failed: unexpected error, see the log",
      ["errors.no_new_data", { minutes: 10 }] => "no new data for 10 minutes",
      "errors.no_file_path" => "Telegram sent no file path",
      "errors.not_local" => "the Bot API server is not in local mode",
      ["errors.wrong_size", { done: 9, total: 10 }] => "got 9 bytes instead of 10",
      ["errors.cannot_move", { reason: "EACCES" }] => "cannot move the file to staging (EACCES)",
      ["errors.cannot_reach", { reason: "OpenTimeout" }] => "cannot reach the server (OpenTimeout)",
      ["errors.incomplete", { done: 9, total: 10 }] => "got 9 of 10 bytes",
      "errors.wrong_part" => "the server sent the wrong part of the file",
      "errors.disk_full" => "cannot write the file (disk full)",
      ["errors.busy", device] => "TV is still busy with the last try. Wait a minute.",
      "errors.no_reason" => "tailscale gave no reason",
      "errors.not_logged_in" => "Tailscale is not logged in, see \"Tailscale login\" in README.md",
      ["errors.tailscale_silent", { reason: "x" }] => "Tailscale does not answer: x",
      ["errors.tailscale_silent", { reason: nil }] => "Tailscale does not answer",
      ["errors.tailscale_not_ready", { reason: "Stopped" }] => "Tailscale is not ready (Stopped)",
      "errors.no_devices" => "devices.yaml has no devices",
      "errors.same_id" => "devices.yaml uses the same id twice",
      "errors.bad_yaml" => "devices.yaml is missing or is not valid YAML",
      "errors.bad_device" => "a device in devices.yaml is not a list of settings",
      ["errors.bad_id", { id: '"a b"' }] => 'devices.yaml: the id "a b" may only have letters, digits, - and _',
      ["errors.no_tailscale_name", { id: "tv" }] => "devices.yaml: tv has no tailscale_name"
    }.each do |(key, values), text|
      assert_equal text, OkuriPetti::Formats.text(key, **values.to_h), "#{key} in message_formats.yml"
    end
  end

  def test_the_code_asks_only_for_known_texts
    code = Dir[File.join(__dir__, "..", "lib", "**", "*.rb")].map { |path| File.read(path) }.join
    asked = code.scan(/Formats\.text\("([\w.]+)"/).flatten + code.scan(/Formats\.error\(:(\w+)/).map { |name,| "errors.#{name}" } +
            code.scan(/tapped\(query, :(\w+)/).map { |name,| "taps.#{name}" }
    assert_operator asked.size, :>, 50
    assert_empty asked - keys(YAML.safe_load_file(OkuriPetti::Formats::PATH))
  end
end
