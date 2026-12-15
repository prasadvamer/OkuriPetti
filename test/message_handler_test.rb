require_relative "test_helper"
require_relative "../lib/teletail/message_handler"

class MessageHandlerTest < Minitest::Test
  # Writes down every call to Telegram.
  class FakeApi
    attr_reader :calls

    def initialize = @calls = []

    def method_missing(name, **options)
      @calls << [name, options]
      Struct.new(:message_id).new(50)
    end

    def respond_to_missing?(*) = true
  end

  DOCUMENT = { file_id: "a", file_unique_id: "u", file_name: "a.zip", file_size: 5 }.freeze

  def setup
    @api = FakeApi.new
    @jobs = []
    jobs = @jobs
    worker = Object.new
    worker.define_singleton_method(:add) do |file, device, status|
      jobs << [file.name, device.id]
      @status = status
    end
    worker.define_singleton_method(:status) { @status }
    @worker = worker
    @yaml = Tempfile.new("devices")
    @yaml.write("devices:\n  - {id: laptop, label: Laptop, tailscale_name: my-laptop}\n  - {id: tv, tailscale_name: tv}\n")
    @yaml.flush
    @handler = TeleTail::MessageHandler.new(api: @api, worker: worker, devices: TeleTail::Devices.new(@yaml.path),
                                            taildrop: self, allowed_ids: [1], logger: SILENT)
  end

  def fields(user, **more)
    { message_id: 7, date: 1, chat: { id: user, type: "private" }, from: { id: user, is_bot: false, first_name: "A" } }.merge(more)
  end

  def send_document(user) = @handler.handle(Telegram::Bot::Types::Message.new(fields(user, document: DOCUMENT)))

  def tap(data, user: 1, file: true)
    question = fields(1, message_id: 50)
    question[:reply_to_message] = fields(1, document: DOCUMENT) if file
    @handler.handle(Telegram::Bot::Types::CallbackQuery.new(
                      id: "q", chat_instance: "c", data: data, message: question, from: { id: user, is_bot: false, first_name: "A" }
                    ))
  end

  def test_a_file_shows_every_device
    send_document(1)
    name, options = @api.calls.fetch(0)
    assert_equal :send_message, name
    assert_equal 7, options[:reply_parameters][:message_id]
    assert_equal %w[to:laptop to:tv cancel], options[:reply_markup][:inline_keyboard].flatten.map { |button| button[:callback_data] }
    assert_empty @jobs
  end

  def test_a_tap_starts_one_job_also_when_tapped_twice
    2.times { tap("to:tv") }
    assert_equal [["a.zip", "tv"]], @jobs
  end

  def test_a_link_works_like_a_file
    message = fields(1, text: "see https://x.test/a.zip.")
    @handler.handle(Telegram::Bot::Types::Message.new(message))
    assert_match "https://x.test/a.zip\nWhere", @api.calls.last[1][:text]
    @handler.handle(Telegram::Bot::Types::CallbackQuery.new(
                      id: "q", chat_instance: "c", data: "to:tv", message: fields(1, message_id: 51, reply_to_message: message),
                      from: { id: 1, is_bot: false, first_name: "A" }
                    ))
    assert_equal [["https://x.test/a.zip", "tv"]], @jobs
  end

  def test_links_in_a_text
    { "Get (https://x.test/a_(1).zip)" => "https://x.test/a_(1).zip", "(https://x.test/a)" => "https://x.test/a",
      "HTTP://x.test/സിനിമ.mkv ok" => "HTTP://x.test/സിനിമ.mkv" }.each do |text, url|
      assert_equal url, TeleTail::Link.from_message(Telegram::Bot::Types::Message.new(fields(1, text: text))).url
    end
    hidden = fields(1, text: "here", entities: [{ type: "text_link", offset: 0, length: 4, url: "https://x.test/b" }])
    assert_equal "https://x.test/b", TeleTail::Link.from_message(Telegram::Bot::Types::Message.new(hidden)).url
    assert_nil TeleTail::Link.from_message(Telegram::Bot::Types::Message.new(fields(1, text: "ftp://x hello")))
  end

  def test_clear_deletes_the_file_and_the_status
    tap("to:tv")
    @worker.status.clear(after: 0).join
    deleted = @api.calls.select { |name, _options| name == :delete_message }
    assert_equal [7, 50], deleted.map { |_name, options| options[:message_id] }
  end

  def test_devices_by_owner
    File.write(@yaml.path, <<~YAML)
      devices:
        - {id: old, label: Old, tailscale_name: old}
        - {id: laptop, label: Laptop, tailscale_name: a, owner: Anu}
        - {id: tv, label: TV, tailscale_name: b, owner: Binu}
        - {id: phone, label: Phone, tailscale_name: c, owner: Anu}
    YAML
    @handler.handle(Telegram::Bot::Types::Message.new(fields(1, text: "/devices")))
    expected = "• Anu\n  Laptop: online\n\n  Phone: offline\n\n\n• Binu\n  TV: offline\n\n\n• Old: offline"
    assert_equal expected, @api.calls.last[1][:text].gsub(TeleTail::MessageHandler::INDENT, "  ")
    send_document(1)
    assert_equal %w[Laptop Phone TV Old], @api.calls.last[1][:reply_markup][:inline_keyboard].flatten.map { |button| button[:text] }.first(4)
  end

  def test_start_removes_an_old_keyboard
    @handler.handle(Telegram::Bot::Types::Message.new(fields(1, text: "/start")))
    assert_equal [TeleTail::MessageHandler::HELP, { remove_keyboard: true }], @api.calls.last[1].values_at(:text, :reply_markup)
  end

  # Stands in for Taildrop#online.
  def online(devices) = devices.to_h { |device| [device, device.id == "laptop"] }

  def test_devices
    @handler.handle(Telegram::Bot::Types::Message.new(fields(1, text: "/devices")))
    assert_equal "• Laptop: online\n\n• tv: offline", @api.calls.last[1][:text]
  end

  def test_cancel
    tap("cancel")
    assert_empty @jobs
    assert_equal [:edit_message_text, "✖️ Cancelled: a.zip"], [@api.calls.last[0], @api.calls.last[1][:text]]
  end

  def test_old_buttons
    tap("to:gone")
    tap("to:tv", file: false)
    assert_empty @jobs
    assert_equal [TeleTail::MessageHandler::OLD_BUTTON] * 2, @api.calls.map { |_name, options| options[:text] }
  end

  def test_strangers_get_no_answer
    send_document(2)
    tap("to:tv", user: 2)
    assert_empty @api.calls
    assert_empty @jobs
  end

  def test_broken_devices_file
    File.write(@yaml.path, "devices: [")
    send_document(1)
    assert_match "devices.yaml", @api.calls.last[1][:text]
  end
end
