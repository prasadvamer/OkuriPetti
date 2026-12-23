require_relative "test_helper"
require_relative "../lib/okuripetti/message_handler"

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
    # Without a device it only shows the question.
    worker.define_singleton_method(:add) do |file, device, status, path: nil, buttons: nil|
      @status = status
      next jobs << [file.name, device.id, *path] if device

      (@asked ||= []) << [file, buttons]
      status.show(OkuriPetti::Formats.text("steps.new_file", title: OkuriPetti::Disk.title(file), count: nil, s: "", question: "Where should it go?"), buttons: buttons)
    end
    worker.define_singleton_method(:asked) { @asked || [] }
    worker.define_singleton_method(:asking) { |_message_id| @asking }
    worker.define_singleton_method(:asking=) { |job| @asking = job }
    worker.define_singleton_method(:choose) { |job, device| (@chosen ||= []) << [job.id, device.id] }
    worker.define_singleton_method(:chosen) { @chosen }
    worker.define_singleton_method(:kept=) { |kept| @kept = kept }
    worker.define_singleton_method(:kept?) { |_message_id| @kept }
    worker.define_singleton_method(:status) { @status }
    worker.define_singleton_method(:jobs) { @list || [] }
    worker.define_singleton_method(:list=) { |list| @list = list }
    worker.define_singleton_method(:unfinished) { @unfinished || [] }
    worker.define_singleton_method(:unfinished=) { |files| @unfinished = files }
    worker.define_singleton_method(:delete_unfinished) do |list|
      list.partition { |file| unfinished.include?(file) }.tap { |deleted, _kept| @unfinished = unfinished - deleted }
    end
    worker.define_singleton_method(:background) { @background || [] }
    worker.define_singleton_method(:background=) { |files| @background = files }
    worker.define_singleton_method(:cancel) do |id, by:|
      next :refused if @list.to_a.any? { |job, *| job.is_a?(Job) && job.id == id && !job.cancellable_by?(by) }

      (@cancelled ||= []) << id
      @list&.first
    end
    worker.define_singleton_method(:cancelled) { @cancelled }
    worker.define_singleton_method(:retry_failed) { |status| (@status = status) && @list&.first }
    @worker = worker
    @staging = Dir.mktmpdir
    @storage = OkuriPetti::Storage.new(@staging, settings: NoWaiting, logger: SILENT)
    @yaml = Tempfile.new("devices")
    @yaml.write("devices:\n  - {id: laptop, label: Laptop, tailscale_name: my-laptop}\n  - {id: tv, tailscale_name: tv}\n")
    @yaml.flush
    @handler = OkuriPetti::MessageHandler.new(api: @api, worker: worker, web: self, background: ->(&work) { work.call }, devices: OkuriPetti::Devices.new(@yaml.path),
                                            taildrop: self, storage: @storage, disk: self, settings: self, allowed_ids: [1], logger: SILENT, refresh: 0.05)
  end

  def teardown = FileUtils.rm_rf(@staging)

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
    assert_equal ["a.zip"], @worker.asked.map { |file, _buttons| file.name } # it is downloaded already
  end

  def test_a_tap_goes_to_the_running_download
    @worker.asking = Job.new("11", nil, nil)
    2.times { tap("to:tv") }
    assert_equal [%w[11 tv]], @worker.chosen
    assert_empty @jobs
  end

  def test_cancel_stops_the_running_download
    @worker.list = [1]
    @worker.asking = Job.new("11", nil, nil)
    tap("cancel", file: false)
    assert_equal ["11"], @worker.cancelled
    assert_empty texts.compact # the job itself tells how it ended
  end

  def test_a_tap_when_the_download_has_just_ended
    @worker.kept = true
    tap("to:tv")
    assert_equal ["Already downloaded. Send it with /files."], texts
    assert_empty @jobs # no second download
  end

  def test_a_tap_starts_one_job_also_when_tapped_twice
    2.times { tap("to:tv") }
    assert_equal [["a.zip", "tv"]], @jobs
  end

  def texts = @api.calls.filter_map { |_name, options| options[:text]&.then { |text| visible(text) } }
  def deleted = @api.calls.filter_map { |name, options| options[:message_id] if name == :delete_message }

  def blank_lines(kind) = kind == :owners ? 1 : 0

  # Stands in for Settings. Only the test that needs it lets the bot's own message go.
  def keep_seconds(_kind) = @keep || 1000

  # Stands in for Disk.
  def free = @broken_disk ? raise("df failed") : 136_000_000_000

  # Stands in for WebDownload#check.
  def check(link)
    raise OkuriPetti::WebDownload::Error, "this is a web page, not a file" if link.url.end_with?("/page")

    link.with(name: "a.zip", size: 5_000_000)
  end

  def test_a_web_page_is_refused_before_the_question
    @handler.handle(Telegram::Bot::Types::Message.new(fields(1, text: "https://x.test/page")))
    assert_equal ["🔎 Checking the link", "❌ Link failed: this is a web page, not a file"], texts
    assert_equal [7], deleted
    assert(@api.calls.none? { |_name, options| options[:reply_markup] })
  end

  def test_a_link_works_like_a_file
    message = fields(1, text: "see https://x.test/a.zip.")
    @handler.handle(Telegram::Bot::Types::Message.new(message))
    name, options = @api.calls.last
    assert_equal [:edit_message_text, "📥 New file:\na.zip (5.0 MB)\n\nWhere should it go?"], [name, visible(options[:text])]
    assert_equal 3, options[:reply_markup][:inline_keyboard].size
    assert_equal ["https://x.test/a.zip", "a.zip"], @worker.asked[0][0].then { |link| [link.url, link.name] }

    # After a restart the bot only has the message, so the name comes later.
    @handler.handle(Telegram::Bot::Types::CallbackQuery.new(
                      id: "q", chat_instance: "c", data: "to:tv", message: fields(1, message_id: 50, reply_to_message: message),
                      from: { id: 1, is_bot: false, first_name: "A" }
                    ))
    assert_equal [["link", "tv"]], @jobs
  end

  def test_links_in_a_text
    { "Get (https://x.test/a_(1).zip)" => "https://x.test/a_(1).zip", "(https://x.test/a)" => "https://x.test/a",
      "HTTP://x.test/സിനിമ.mkv ok" => "HTTP://x.test/സിനിമ.mkv" }.each do |text, url|
      assert_equal url, OkuriPetti::Link.from_message(Telegram::Bot::Types::Message.new(fields(1, text: text))).url
    end
    hidden = fields(1, text: "here", entities: [{ type: "text_link", offset: 0, length: 4, url: "https://x.test/b" }])
    assert_equal "https://x.test/b", OkuriPetti::Link.from_message(Telegram::Bot::Types::Message.new(hidden)).url
    assert_nil OkuriPetti::Link.from_message(Telegram::Bot::Types::Message.new(fields(1, text: "ftp://x hello")))
  end

  def test_clear_deletes_the_file_and_the_status
    tap("to:tv")
    assert_empty deleted
    @keep = 0
    @worker.status.finish("done").join
    assert_equal [7, 50], deleted
  end

  def test_devices_by_owner
    File.write(@yaml.path, <<~YAML)
      devices:
        - {id: old, label: Old, tailscale_name: old}
        - {id: older, label: Older, tailscale_name: older}
        - {id: laptop, label: Laptop, tailscale_name: a, owner: Anu}
        - {id: tv, label: TV, tailscale_name: b, owner: Binu}
        - {id: phone, label: Phone, tailscale_name: c, owner: Anu}
    YAML
    @handler.handle(Telegram::Bot::Types::Message.new(fields(1, text: "/devices")))
    expected = "• Anu\n  Laptop: online\n  Phone: offline\n\n• Binu\n  TV: offline\n\n• Old: offline\n\n• Older: offline"
    assert_equal expected, texts.last.gsub(OkuriPetti::MessageHandler::INDENT, "  ")
    send_document(1)
    assert_equal [%w[Old], %w[Older], %w[Anu], %w[Laptop Phone], %w[Binu], %w[TV]],
                 @api.calls.last[1][:reply_markup][:inline_keyboard].map { |row| row.map { |button| button[:text] } }.first(6)
  end

  def test_menu
    @handler.set_menu
    name, options = @api.calls.last
    assert_equal :set_my_commands, name
    assert_equal %w[start files status devices retry], options[:commands].map { |entry| entry[:command] }
    assert_equal "📗 Sends a file to a device", options[:commands][1][:description]
  end

  def test_start_removes_an_old_keyboard
    @handler.handle(Telegram::Bot::Types::Message.new(fields(1, text: "/start")))
    text, markup = @api.calls.first[1].values_at(:text, :reply_markup)
    assert_equal({ remove_keyboard: true }, markup)
    assert_includes text, "to a device\n\n⏳ /status"
  end

  # Stands in for Taildrop#online.
  def online(devices)
    raise @online_error if @online_error

    devices.to_h { |device| [device, device.id == "laptop"] }
  end

  def test_devices_does_not_block_the_bot
    waiting = []
    @handler.instance_variable_set(:@background, ->(&work) { waiting << work })
    command("/devices")
    assert_empty @api.calls
    command("/start")
    assert_includes texts.last, "/status"
    waiting.each(&:call)
    assert_equal "• Laptop: online\n\n• tv: offline", texts.last
  end

  def test_devices_tells_what_is_wrong
    @online_error = OkuriPetti::Taildrop::Error.new("Tailscale does not answer")
    command("/devices")
    assert_equal ["❌ Tailscale does not answer"], texts
    @online_error = IOError.new("secret")
    command("/devices")
    assert_equal UNEXPECTED, texts.last
  end

  UNEXPECTED = "❌ Failed: unexpected error, see the log".freeze

  # Every use of the kept files fails. Returns the log.
  def break_storage
    @storage.define_singleton_method(:all) { raise IOError, "secret" }
    StringIO.new.tap { |log| @handler.instance_variable_set(:@logger, Logger.new(log)) }
  end

  def test_an_unexpected_error_does_not_stop_the_bot
    log = break_storage
    command("/files")
    assert_equal [UNEXPECTED], texts
    assert_empty deleted # the user's message stays
    tap("file:ab12cd34", file: false)
    assert_equal [:answer_callback_query, UNEXPECTED.delete_prefix("❌ ")], [@api.calls.last[0], texts.last]
    assert_match "IOError in ", log.string
    refute_match "secret", log.string
    command("/start") # the next message works
    assert_includes texts.last, "/status"
  end

  def test_an_unexpected_error_that_cannot_be_told
    log = break_storage
    @api.define_singleton_method(:send_message) { |**| raise IOError, "secret" }
    command("/files")
    assert_equal 2, log.string.scan("IOError in ").size
    refute_match "secret", log.string
  end

  def test_devices
    @handler.handle(Telegram::Bot::Types::Message.new(fields(1, text: "/devices")))
    assert_equal "• Laptop: online\n\n• tv: offline", texts.last
    assert_equal [7], deleted
  end

  def test_cancel
    tap("cancel")
    assert_empty @jobs
    assert_equal "🛑 Cancelled:\na.zip (5 B)", texts.last
    assert_equal [7], deleted
  end

  def command(text) = @handler.handle(Telegram::Bot::Types::Message.new(fields(1, text: text)))
  def buttons = @api.calls.reverse.find { |_name, options| options[:reply_markup] }[1][:reply_markup][:inline_keyboard].flatten.map(&:values)

  def keep(folder, name)
    FileUtils.mkdir_p(File.join(@staging, folder))
    File.join(@staging, folder, name).tap { |path| File.write(path, "x") }
  end

  def test_send_a_kept_file_to_another_device
    path = keep("ab12cd34", "a.zip")
    @storage.delivered(path, "Anu's Laptop")
    @storage.delivered(path, "TV")
    command("/files")
    assert_equal [["1️⃣", "file:ab12cd34"]], buttons
    list = "📗 Downloaded files\n\n1️⃣ a.zip (1 B) · 6h left\n  ✅ Anu's Laptop\n  ✅ TV\n\nSelect a file with the numbers below."
    assert_equal list, texts.last.gsub(OkuriPetti::MessageHandler::INDENT, "  ")
    assert_equal [7], deleted
    refute @api.calls.first[1].key?(:reply_parameters)
    tap("file:ab12cd34", file: false)
    assert_equal "📗 Kept file:\na.zip (1 B)\n#{OkuriPetti::Keyboard::WIDE}\nWhere should it go?", texts.last
    assert_equal %w[send:ab12cd34:laptop send:ab12cd34:tv back drop:ab12cd34], buttons.map(&:last)
    tap("back", file: false)
    assert_equal list, texts.last.gsub(OkuriPetti::MessageHandler::INDENT, "  ")
    assert_empty @jobs
    tap("file:ab12cd34", file: false)
    2.times { tap("send:ab12cd34:tv", file: false) }
    assert_equal [["a.zip", "tv", path]], @jobs
    assert_nil @worker.status.message_id # the job gets a message of its own

    # The list is back, and can send again.
    assert_equal list, texts.last.gsub(OkuriPetti::MessageHandler::INDENT, "  ")
    assert_equal [["1️⃣", "file:ab12cd34"]], buttons
    tap("file:ab12cd34", file: false)
    tap("send:ab12cd34:laptop", file: false)
    assert_equal [["a.zip", "tv", path], ["a.zip", "laptop", path]], @jobs
  end

  def test_a_long_name_can_break_next_to_its_number
    path = keep("ab12cd34", "Some_Film.2026-x264.mkv")
    command("/files")
    shown = @api.calls.filter_map { |_name, options| options[:text] }.last
    assert_includes shown, "1️⃣ Some_\u200BFilm.\u200B2026-\u200Bx264.\u200Bmkv (1 B) · 24h left"
    tap("send:ab12cd34:tv", file: false)
    assert_equal [["Some_Film.2026-x264.mkv", "tv", path]], @jobs # the file itself keeps its name
  end

  def test_files_without_a_known_device
    keep("ab12cd34", "new.zip")
    File.write(File.join(File.dirname(keep("ab12cd35", "old.zip")), ".delivered"), "") # sent by an older version
    command("/files")
    lines = texts.last.gsub(OkuriPetti::MessageHandler::INDENT, "  ").split("\n\n")
    assert_equal ["new.zip (1 B) · 24h left", "old.zip (1 B) · 6h left\n  ✅ Sent"], lines[1..2].map { |line| line.split(" ", 2).last }.sort
  end

  def test_the_time_that_is_left
    dir = File.dirname(keep("ab12cd34", "a.zip"))
    { 0 => "24h", 3 => "21h", 22.6 => "1h", 23.5 => "30 min", 30 => "0 min" }.each do |hours, left|
      FileUtils.touch(dir, mtime: Time.now - hours * 3600)
      command("/files")
      assert_includes texts.last, "a.zip (1 B) · #{left} left\n"
    end
  end

  def test_status_without_the_free_space
    @broken_disk = true
    command("/status")
    assert_equal "No 📁 File or 🔗 Link is waiting to be sent now.", texts.last
  end

  def test_delete_a_kept_file
    keep("ab12cd34", "a.zip")
    keep("ab12cd35", "b.zip")
    tap("drop:../../x", file: false)
    assert_equal 2, @storage.all.size
    tap("drop:ab12cd35", file: false)
    assert_equal [["1️⃣", "file:ab12cd34"]], buttons # the list is back
    tap("drop:ab12cd34", file: false)
    assert_empty @storage.all
    assert_equal "No 📁 File is kept now.", texts.last
    tap("file:ab12cd34", file: false)
    assert_equal "This file is not kept any more", texts.last
    command("/files")
    assert_equal "No 📁 File is kept now.", texts.last
  end

  def unfinished(name, gigabytes, minutes)
    OkuriPetti::TelegramDownload::Unfinished.new(path: "/t/#{gigabytes}", name: name, bytes: gigabytes * 10**9, time: Time.now - minutes * 60)
  end

  BLOCK = "🧩 Unfinished downloads:\nmovie.mkv\n3.0 GB · stopped 1 h ago\n\n2.0 GB · stopped 20 min ago\n\n1.0 GB · stopped 3 days ago".freeze

  def test_unfinished_downloads_below_the_files
    keep("ab12cd34", "a.zip")
    @worker.unfinished = [unfinished("movie.mkv", 3, 100), unfinished(nil, 2, 20), unfinished(nil, 1, 3 * 24 * 60)]
    command("/files")
    assert_equal "📗 Downloaded files\n\n1️⃣ a.zip (1 B) · 24h left\n\n#{BLOCK}\n\nSelect a file with the numbers below.", texts.last
    assert_equal [["1️⃣", "file:ab12cd34"], ["🗑 Delete unfinished (6.0 GB)", "clean"]], buttons
  end

  def test_delete_the_unfinished_downloads
    list = [unfinished("movie.mkv", 3, 100), unfinished(nil, 2, 20), unfinished(nil, 1, 3 * 24 * 60)]
    @worker.unfinished = list
    command("/files")
    assert_equal "No 📁 File is kept now.\n\n#{BLOCK}", texts.last
    assert_equal ["clean"], buttons.map(&:last)
    tap("clean", file: false)
    assert_equal "🗑 Delete 3 unfinished downloads?\n6.0 GB", texts.last
    assert_equal [["🗑 Delete", "wipe"], ["⬅️ Back", "back"]], buttons
    tap("back", file: false)
    assert_equal "No 📁 File is kept now.\n\n#{BLOCK}", texts.last
    assert_equal list, @worker.unfinished
    tap("clean", file: false)
    @worker.unfinished = [*list.first(2), unfinished(nil, 5, 30)] # one is in use again, and one is not in the question
    tap("wipe", file: false)
    assert_equal "🗑 Deleted 2 unfinished downloads\n5.0 GB\n\nIn use again, not deleted: 1", texts[-2]
    assert_equal "No 📁 File is kept now.\n\n🧩 Unfinished downloads:\n5.0 GB · stopped 30 min ago", texts.last
  end

  def test_delete_unfinished_downloads_late
    @worker.unfinished = [unfinished(nil, 2, 20)]
    tap("wipe", file: false) # the bot was restarted after the question
    assert_equal "🗑 Delete 1 unfinished download?\n2.0 GB", texts.last
    assert_equal 1, @worker.unfinished.size
    tap("wipe", file: false)
    assert_equal "No 📁 File is kept now.", texts.last
    2.times { |i| tap(%w[wipe clean][i], file: false) }
    assert_equal 2, texts.count("There is nothing to delete any more.")
    assert_equal "No 📁 File is kept now.", texts.last
  end

  def test_a_list_goes_away_also_after_a_choice
    keep("ab12cd34", "a.zip")
    @keep = 0.1
    command("/files")
    wait_until { deleted.include?(50) }
    tap("file:ab12cd34", file: false)
    tap("send:ab12cd34:tv", file: false)
    wait_until { deleted.count(50) == 2 }
    sleep 0.3
    assert_equal 2, deleted.count(50)
  end

  # users: who may cancel it.
  Job = Struct.new(:id, :file, :device, :users, :path) do
    def cancellable_by?(user) = (users || [1]).include?(user)
  end

  def test_the_queue_has_cancel_buttons_only_for_what_the_user_may_cancel
    file = OkuriPetti::IncomingFile.new(id: "x", name: "a", size: 5)
    tv = Struct.new(:title).new("TV")
    @worker.list = [[Job.new("11", file, tv, [2]), "x"], [Job.new("22", file, tv, [1, 2]), nil], [Job.new("33", file, tv, [2]), nil]]
    command("/status")
    assert_equal 2, texts.last.scan("send to TV").size # all are in the list
    assert_equal [["2️⃣ 🛑 Cancel", "ask:22"]], buttons
    @worker.list = [@worker.jobs[0]]
    command("/status")
    refute(@api.calls.reverse.find { |name, _options| name == :send_message }[1].key?(:reply_markup))
  end

  def test_a_file_that_is_here_waits_only_to_be_sent
    file = OkuriPetti::IncomingFile.new(id: "x", name: "a", size: 5)
    @worker.list = [running, [Job.new("22", file, TV, nil, "/a"), nil, nil]]
    command("/status")
    assert_includes texts.last, "2️⃣ ⏳ Waiting to send to TV:\na (5 B)"
  end

  BACKGROUND = "⬇️ Still downloading in the background (cancelled):".freeze

  def test_cancelled_downloads_that_go_on
    @worker.background = %w[a b].map { |name| OkuriPetti::IncomingFile.new(id: name, name: name, size: 5) }
    @worker.list = [running]
    command("/status")
    assert_equal "Current Queue\n\n1️⃣ 📤 Sending to TV 1.00%:\na\n\n#{BACKGROUND}\na (5 B)\nb (5 B)\n\n💾 136 GB free", texts.last
    assert_equal 1, buttons.size # none for them
  end

  # They must not keep the queue open.
  def test_only_cancelled_downloads_are_left
    @worker.background = Array.new(7) { |i| OkuriPetti::IncomingFile.new(id: i.to_s, name: "f#{i}", size: 5) }
    @keep = 0.05
    command("/status")
    assert_equal "No 📁 File or 🔗 Link is waiting to be sent now.\n\n#{BACKGROUND}\n" \
                 "f0 (5 B)\nf1 (5 B)\nf2 (5 B)\nf3 (5 B)\nf4 (5 B)\n… and 2 more\n\n💾 136 GB free", texts.last
    wait_until { deleted.include?(50) }
  end

  NOT_ALLOWED = "Only the sender or the owner of the device can cancel this.".freeze

  def test_an_old_button_cannot_cancel_the_file_of_somebody_else
    job = Job.new("11", OkuriPetti::IncomingFile.new(id: "x", name: "a", size: 5), nil, [2])
    @worker.list = [[job, "x"]]
    tap("ask:11", file: false)
    assert_equal [NOT_ALLOWED], texts # no question
    tap("stop:11", file: false) # a question that was still open
    assert_includes texts, NOT_ALLOWED
    assert_equal 2, texts.count(NOT_ALLOWED)
    @worker.asking = job # the button on the message with the progress
    tap("cancel", file: false)
    assert_equal 3, texts.count(NOT_ALLOWED)
    assert_nil @worker.cancelled
  end

  def test_queue
    command("/status")
    assert_equal "No 📁 File or 🔗 Link is waiting to be sent now.\n\n💾 136 GB free", texts.last
    file = OkuriPetti::IncomingFile.new(id: "x", name: "a.mkv", size: 5)
    tv = Struct.new(:title).new("TV")
    first = Job.new("11", file, tv)
    @worker.list = [[first, "⬇️ 42.00%:\n2 B / 5 B\na.mkv", nil], [Job.new("22", file.with(name: "b"), tv), nil, first],
                    [Job.new("33", file.with(name: "c"), nil), nil, :any]]
    command("/status")
    assert_equal "Current Queue\n\n1️⃣ ⬇️ 42.00%:\n2 B / 5 B\na.mkv\n\n2️⃣ ⏳ Waiting to download, then send to TV:\nb (5 B)\n\nWaiting for 1️⃣ to finish\n\n" \
                 "3️⃣ ⏳ Waiting to download:\nc (5 B)\n\nWaiting for any current transfer to finish\n\n💾 136 GB free", texts.last
    assert_equal ["1️⃣ 🛑 Cancel", "2️⃣ 🛑 Cancel", "3️⃣ 🛑 Cancel"], buttons.map(&:first)
    assert_equal %w[ask:11 ask:22 ask:33], buttons.map(&:last)
    tap("ask:22", file: false)
    assert_equal "🛑 Cancel this one?\nb (5 B)\n\nFor TV", texts.last
    assert_equal %w[stop:22 close], buttons.map(&:last)
    assert_nil @worker.cancelled
    tap("close", file: false) # the list comes back
    assert_nil @worker.cancelled
    assert_equal %w[ask:11 ask:22 ask:33], buttons.map(&:last)

    tap("ask:22", file: false)
    @worker.list = [@worker.jobs[0], @worker.jobs[2]]
    tap("stop:22", file: false)
    assert_equal ["22"], @worker.cancelled
    assert texts.last.start_with?("Current Queue\n\n1️⃣ ⬇️ 42.00%:\n2 B / 5 B\na.mkv\n\n2️⃣ ⏳ Waiting to download:\nc (5 B)")
    assert_equal [["1️⃣ 🛑 Cancel", "ask:11"], ["2️⃣ 🛑 Cancel", "ask:33"]], buttons
    refute_includes deleted, 50
    @worker.list = [[first, "⬇️ 50.00%:\na.mkv", nil]] # and stays current
    wait_until { texts.last.include?("50.00%") }
  end

  def test_the_last_cancel_leaves_an_empty_queue
    @keep = 0.1
    tap("stop:11", file: false)
    name, options = @api.calls.reverse.find { |call, _options| call == :edit_message_text }
    assert_equal ["No 📁 File or 🔗 Link is waiting to be sent now.\n\n💾 136 GB free", nil], [options[:text], options[:reply_markup]], name
    wait_until { deleted.include?(50) }
  end

  def test_the_queue_message_stays_current
    file = OkuriPetti::IncomingFile.new(id: "x", name: "a", size: 5)
    job = Job.new("11", file, Struct.new(:title).new("TV"))
    @worker.list = [[job, "📤 Sending to TV 0.10%:\na"]]
    command("/status")
    @worker.list = [[job, "📤 Sending to TV 0.20%:\na"]]
    wait_until { texts.last == "Current Queue\n\n1️⃣ 📤 Sending to TV 0.20%:\na\n\n💾 136 GB free" }
    assert_equal :edit_message_text, @api.calls.last[0]
    assert_equal [["1️⃣ 🛑 Cancel", "ask:11"]], buttons

    tap("ask:11", file: false) # the question must not be replaced by the list
    @worker.list = [[job, "📤 Sending to TV 0.30%:\na"]]
    sleep 0.2
    assert_match "Cancel this one?", texts.last
  end

  def test_the_queue_message_goes_away_when_all_is_done
    @worker.list = [[Job.new("11", OkuriPetti::IncomingFile.new(id: "x", name: "a", size: 5), nil), "x"]]
    command("/status")
    @worker.list = []
    wait_until { deleted.include?(50) }
  end

  def test_a_long_queue_fits_into_one_message
    file = OkuriPetti::IncomingFile.new(id: "x", name: "n" * 200, size: 999_000_000)
    @worker.list = [[Job.new("ab12cd34", file, Struct.new(:title).new("Some long device name")), nil]] * 20
    command("/status")
    sent = @api.calls.filter_map { |_name, options| options[:text] }.last
    assert_operator sent.encode("UTF-16LE").bytesize / 2, :<=, 4096
    count = buttons.size
    assert_includes 12..15, count
    assert texts.last.end_with?("… and #{20 - count} more\n\n💾 136 GB free")
    assert_equal (count / 2.0).ceil, @api.calls.reverse.find { |_, options| options[:reply_markup] }[1][:reply_markup][:inline_keyboard].size
    assert buttons[11][0].start_with?("1️⃣2️⃣ 🛑")
  end

  def test_retry_command
    command("/retry")
    assert_equal "No 📁 File or 🔗 Link to retry now.", texts.last
    @worker.define_singleton_method(:retry_failed) { |_status| Job.new("11", nil, nil) } # it asks for the device again
    before = texts.size
    command("/retry")
    assert_equal before, texts.size # the job itself shows what happens
    assert_equal [7] * 2, deleted
  end

  TV = Struct.new(:title).new("TV")

  # One running job, which the queue shows.
  def running(id = "11", name: "a", device: TV)
    [Job.new(id, OkuriPetti::IncomingFile.new(id: "x", name: name, size: 5), device), "📤 Sending to TV 1.00%:\n#{name}", nil]
  end

  # Gives every message its own id. Returns those that are in the chat: { id => text }.
  def chat
    shown = {}
    @api.define_singleton_method(:send_message) do |text:, **options|
      @calls << [:send_message, { text: text, **options }]
      id = 100 + @calls.size
      shown[id] = text.delete("\u200B")
      Struct.new(:message_id).new(id)
    end
    @api.define_singleton_method(:edit_message_text) { |message_id:, text:, **| shown[message_id] = text.delete("\u200B") }
    @api.define_singleton_method(:delete_message) { |message_id:, **| shown.delete(message_id) }
    shown
  end

  def queues(shown) = shown.select { |_id, text| text.start_with?("Current Queue") }

  def test_the_queue_comes_after_every_choice_of_a_device
    path = keep("ab12cd34", "a.zip")
    choices = {
      "a new file or link" => -> { @worker.asking = Job.new("11", nil, nil); tap("to:tv") },
      "after a restart" => -> { @worker.asking = nil; @handler.instance_variable_get(:@answered).clear; tap("to:tv") },
      "/files" => -> { tap("file:ab12cd34", file: false); tap("send:ab12cd34:tv", file: false) },
      "/retry" => -> { @worker.define_singleton_method(:retry_failed) { |_status| @list[0][0] }; command("/retry") },
      "/status" => -> { command("/status") }
    }
    shown = chat
    @worker.define_singleton_method(:choose) { |job, _device| job }
    @worker.list = [running]
    choices.each do |name, choice|
      before = queues(shown).keys
      choice.call
      assert_equal 1, queues(shown).size, name
      refute_equal before, queues(shown).keys, name # a new one at the bottom
    end
    assert_equal ["Current Queue\n\n1️⃣ 📤 Sending to TV 1.00%:\na\n\n💾 136 GB free"], queues(shown).values
    assert(@api.calls.select { |name, options| name == :send_message && options[:text].start_with?("Current") }.all? { |_, options| options[:disable_notification] })
    assert_equal [["a.zip", "tv"], ["a.zip", "tv", path]], @jobs
  end

  def test_the_queue_stays_until_nothing_is_left
    @keep = 0.05
    shown = chat
    @worker.list = [running]
    command("/status")
    sleep 0.3
    assert_equal 1, queues(shown).size
    @worker.list = []
    wait_until { shown.empty? }
    @worker.list = [running]
    command("/status")
    assert_equal 1, queues(shown).size
  end

  def test_each_chat_has_its_own_queue
    @handler.instance_variable_set(:@allowed_ids, [1, 2])
    shown = chat
    @worker.list = [running]
    [1, 2, 1].each { |user| @handler.handle(Telegram::Bot::Types::Message.new(fields(user, text: "/status"))) }
    assert_equal 2, queues(shown).size
  end

  def test_the_queue_comes_back_when_nobody_answers_the_cancel_question
    shown = chat
    @worker.list = [running]
    command("/status")
    id = queues(shown).keys.first
    ask = lambda do
      @handler.handle(Telegram::Bot::Types::CallbackQuery.new(id: "q", chat_instance: "c", data: "ask:11", message: fields(1, message_id: id),
                                                              from: { id: 1, is_bot: false, first_name: "A" }))
    end
    @keep = 0.2
    ask.call
    assert_match "Cancel this one?", shown[id]
    wait_until { shown[id].start_with?("Current Queue") }
    @worker.list = [running(name: "later")] # and it is current again
    wait_until { shown[id].include?("later") }
    ask.call
    @worker.list = [] # it ends during the question
    wait_until { shown.empty? }
  end

  def test_a_file_that_is_done_before_the_queue_opens
    shown = chat
    @worker.define_singleton_method(:choose) { |job, _device| job }
    @worker.asking = Job.new("11", nil, nil)
    tap("to:tv")
    assert_empty shown
  end

  def test_yes_cancels
    tap("stop:11", file: false)
    assert_equal ["11"], @worker.cancelled
  end

  def test_old_buttons
    tap("to:gone")
    tap("to:tv", file: false)
    assert_empty @jobs
    assert_equal ["This button is old. Send the file or link again."] * 2, @api.calls.map { |_name, options| options[:text] }
  end

  def test_the_name_of_an_owner_does_nothing
    tap("owner", file: false)
    assert_equal [[:answer_callback_query, { callback_query_id: "q", text: nil }]], @api.calls
    assert_empty @jobs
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
    assert_match "devices.yaml", texts.last
  end
end
