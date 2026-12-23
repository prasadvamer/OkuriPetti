require_relative "test_helper"
require_relative "../lib/okuripetti/devices"
require_relative "../lib/okuripetti/incoming_file"
require_relative "../lib/okuripetti/worker"

class WorkerTest < Minitest::Test
  FILE = OkuriPetti::IncomingFile.new(id: "x", name: "a.mkv", size: 3_000_000_000)
  LAPTOP = OkuriPetti::Devices::Device.new(id: "laptop", label: "Laptop", tailscale_name: "my-laptop")

  TV = LAPTOP.with(id: "tv", label: "TV", tailscale_name: "my-tv")

  def setup
    @staging = Dir.mktmpdir
    @storage = OkuriPetti::Storage.new(@staging, settings: NoWaiting, logger: SILENT)
    @path = File.join(@staging, "ab12cd34", "a.mkv")
    FileUtils.mkdir_p(File.dirname(@path))
    File.write(@path, "x")
  end

  def teardown = FileUtils.rm_rf(@staging)

  def worker(web: nil, download: ->(_file) { @path }, send_file: ->(_path, _device) {}, free: 10**12)
    download.define_singleton_method(:cancelled) { [] } unless download.respond_to?(:cancelled)
    disk = OkuriPetti::Disk.new([])
    disk.define_singleton_method(:free) { free }
    taildrop = Object.new
    taildrop.define_singleton_method(:send_file, &send_file)
    OkuriPetti::Worker.new(download: download, web: web, disk: disk, taildrop: taildrop, storage: @storage, logger: SILENT)
  end

  # Returns the steps for the queue, and then what the job tells in the chat.
  def run_job(file: FILE, path: nil, **options)
    @status = status = FakeStatus.new
    @worker = worker(**options)
    job = OkuriPetti::Worker::Job.new(file: file, device: LAPTOP, status: status, path: path)
    steps = []
    job.define_singleton_method(:step=) { |text| steps << visible(super(text).call) }
    @worker.run(job)
    assert_equal 1, status.texts.size # only the end
    steps + status.texts
  end

  def test_all_steps
    texts = run_job(download: ->(_file, &progress) { progress.call(1_260_000_000); @path },
                    send_file: ->(_path, _device, &progress) { progress.call(70) })
    assert_equal ["🔎 Checking:\na.mkv (3.0 GB)", "⬇️ Downloading 0.00%, then send to Laptop:\n0 B / 3.0 GB\na.mkv", "⬇️ Downloading 42.00%, then send to Laptop:\n1.3 GB / 3.0 GB\na.mkv",
                  "📤 Sending to Laptop 0.00%:\n0 B / 3.0 GB\na.mkv", "📤 Sending to Laptop 70.00%:\n2.1 GB / 3.0 GB\na.mkv",
                  "✅ Delivered to Laptop:\na.mkv (3.0 GB)"], texts
    assert_equal [[@path, ["Laptop"]]], @storage.all.map { |file| [file.path, file.devices] }
    assert_equal :result, @status.keep
  end

  def test_the_progress_with_the_question
    half = ->(_file, &progress) { progress.call(1_500_000_000); sleep }
    start(download: half) do
      a = ask("a", 1)
      wait_until { a.texts.last == "⬇️ Downloading 50.00%:\n1.5 GB / 3.0 GB\na\n\nWhere should it go?" }
      assert_equal "⬇️ Downloading 50.00%:\n1.5 GB / 3.0 GB\na", @worker.jobs[0][1] # for /status
    end
  end

  def test_the_time_left_goes_on_in_the_queue
    now = 0.0
    OkuriPetti::Progress.define_singleton_method(:new) { |size| super(size, clock: -> { now }) }
    part = lambda do |_path, _device, &progress|
      [0, 30, 60].each { |percent| progress.call(percent); now += 15 if percent < 60 }
      sleep
    end
    start(send_file: part) do
      @worker.add(FILE, LAPTOP, FakeStatus.new, path: @path)
      line = "📤 Sending to Laptop 60.00%:\n1.8 GB / 3.0 GB · 60 MB/s"
      wait_until { @worker.jobs[0]&.at(1).to_s.include?("60.00%") }
      assert_equal "#{line} · 20s left\na.mkv", visible(@worker.jobs[0][1])
      now += 10
      assert_equal "#{line} · 10s left\na.mkv", visible(@worker.jobs[0][1])
      now += 1 # nothing moves
      assert_equal "#{line}\na.mkv", visible(@worker.jobs[0][1])
    end
  ensure
    OkuriPetti::Progress.singleton_class.send(:remove_method, :new)
  end

  def test_long_names_can_break_in_every_message
    shown = []
    status = FakeStatus.new
    status.define_singleton_method(:show) { |text, **| shown << text }
    job = OkuriPetti::Worker::Job.new(file: FILE.with(name: "a_b.mkv"), device: LAPTOP, status: status)
    job.define_singleton_method(:step=) { |text| shown << super(text).call }
    worker(download: ->(_file, &progress) { progress.call(1); @path }, send_file: ->(_path, _device, &progress) { progress.call(1) }).run(job)
    assert_equal 6, shown.size
    shown.each { |text| assert_includes text, "\na_\u200Bb.\u200Bmkv" }
  end

  def test_the_owner_is_shown
    status = FakeStatus.new
    start { @worker.add(FILE, LAPTOP.with(owner: "Anu"), status); wait_until { status.texts.any? } }
    assert_equal ["✅ Delivered to Anu's Laptop:\na.mkv (3.0 GB)"], status.texts
  end

  def test_the_question_goes_away_with_the_choice
    start(download: downloads(started = [])) do
      a = ask("a", 1)
      b = ask("b", 2)
      wait_until { a.texts.size == 3 } # new, checking, downloading
      before = b.texts.size
      [1, 2].each { |id| @worker.choose(@worker.asking(id), LAPTOP) }
      assert_equal [1, 1], [a.removed, b.removed]
      2.times { @release << 1 }
      wait_until { [a, b].all? { |status| status.texts.last.to_s.start_with?("✅ Delivered") } }
      assert_equal [4, before + 1], [a.texts.size, b.texts.size] # only the end, in a new message
      assert_equal [1, 1], [a.removed, b.removed] # which stays
    end
  end

  def test_the_queue_shows_the_device_as_soon_as_it_is_chosen
    go_on = Queue.new
    download = lambda do |_file, &progress|
      progress.call(1_500_000_000)
      go_on.pop
      progress.call(1_500_000_000)
      sleep
    end
    start(download: download) do
      ask("a", 1)
      wait_until { @worker.jobs[0][1].start_with?("⬇️ Downloading 50.00%:\n") }
      @worker.choose(@worker.asking(1), LAPTOP)
      go_on << 1
      wait_until { @worker.jobs[0][1].start_with?("⬇️ Downloading 50.00%, then send to Laptop:\n") }
    end
  end

  # One comes from /files, the other was just downloaded.
  def test_a_file_that_waits_for_its_device
    go_on = Queue.new
    start(send_file: ->(_path, _device) { go_on.pop }) do
      @worker.add(@storage.all.first, LAPTOP, first = FakeStatus.new, path: @path)
      wait_until { @worker.jobs.first&.at(1).to_s.start_with?("📤") }
      second = add("b")
      wait_until { @worker.jobs.any? { |_job, step| step == "⏳ Waiting to send to Laptop:\nb (3.0 GB)" } }
      jobs = @worker.jobs
      job, _step, reason = jobs.find { |found,| found.file.name == "b" }
      assert_equal "a.mkv", reason.file.name
      refute_same job, reason
      assert_nil jobs.find { |found,| found.equal?(reason) }[2]
      go_on << 1
      wait_until { @worker.jobs.map { |found, step, why| [found.file.name, step[0], why] } == [["b", "📤", nil]] }
      go_on << 1
      wait_until { [first, second].all? { |status| status.texts.last.to_s.start_with?("✅ Delivered") } }
    end
  end

  # The job ends while the choice still removes the question. Then the result must not go away.
  def test_a_job_that_ends_during_the_choice
    start(download: downloads([])) do
      status = ask("a", 1)
      order = []
      status.define_singleton_method(:start_over) { sleep 0.2; order << :removed }
      status.define_singleton_method(:finish) { |*, **| order << :finished }
      wait_until { @worker.jobs.first&.at(1).to_s.start_with?("⬇️") }
      choice = Thread.new { @worker.choose(@worker.asking(1), LAPTOP) }
      @release << 1
      choice.join
      wait_until { order.include?(:finished) }
      sleep 0.3
      assert_equal %i[removed finished], order
    end
  end

  def test_no_space_means_no_download
    texts = run_job(download: ->(_) { flunk }, free: 3_100_000_000)
    assert_equal "❌ Not enough space: need 3.3 GB, have 3.1 GB\na.mkv (3.0 GB)\n\nDelete a kept file with /files, then send /retry", texts.last
  end

  def test_failed_download_tells_where_it_stopped_and_sends_nothing
    texts = run_job(download: ->(_file, &progress) { progress.call(300_000_000); raise OkuriPetti::TelegramDownload::Error, "gone" },
                    send_file: ->(*) { flunk })
    assert_equal "❌ Download failed at 10.00%: gone\na.mkv (3.0 GB)", texts.last
  end

  def test_failed_delivery_keeps_the_file
    texts = run_job(send_file: ->(*) { raise OkuriPetti::Taildrop::Error, "Laptop is offline" })
    assert_equal "❌ Not delivered: Laptop is offline\na.mkv (3.0 GB)\n\nThe file is kept. /retry sends it again.", texts.last
    assert_equal [[@path, false]], @storage.all.map { |file| [file.path, file.delivered] }
    assert_equal :error, @status.keep
  end

  LINK = OkuriPetti::Link.new(url: "https://x.test/a", name: "link", size: nil)

  def test_link
    path = @path
    web = Object.new
    web.define_singleton_method(:check) { |link| link.with(name: "a.zip", size: 5_000_000) }
    web.define_singleton_method(:call) { |_link, &progress| progress.call(1_000_000); path }
    texts = run_job(file: LINK, web: web, download: ->(_) { flunk })
    assert_equal ["🔎 Checking:\nlink", "⬇️ Downloading 0.00%, then send to Laptop:\n0 B / 5.0 MB\na.zip", "⬇️ Downloading 20.00%, then send to Laptop:\n1.0 MB / 5.0 MB\na.zip",
                  "📤 Sending to Laptop 0.00%:\n0 B / 5.0 MB\na.zip", "✅ Delivered to Laptop:\na.zip (5.0 MB)"], texts
  end

  def test_bad_link
    web = Object.new
    web.define_singleton_method(:check) { |_link| raise OkuriPetti::WebDownload::Error, "HTTP 404 Not Found" }
    assert_equal "❌ Link failed: HTTP 404 Not Found", run_job(file: LINK, web: web).last # it has no name yet
    assert_equal "❌ Link failed: HTTP 404 Not Found\na.zip (5.0 MB)", run_job(file: LINK.with(name: "a.zip", size: 5_000_000), web: web).last
  end

  def test_an_unexpected_error_names_the_file
    assert_equal "❌ Failed: unexpected error, see the log\na.mkv (3.0 GB)", run_job(download: ->(_) { raise "bug" }).last
  end

  def test_the_log_does_not_name_the_file
    log = StringIO.new
    failing = worker(send_file: ->(*) { raise OkuriPetti::Taildrop::Error, "Laptop is offline" })
    failing.instance_variable_set(:@logger, Logger.new(log))
    failing.run(OkuriPetti::Worker::Job.new(file: FILE, device: LAPTOP, status: FakeStatus.new))
    assert_includes log.string, "Laptop is offline"
    refute_includes log.string, "a.mkv"
  end

  def test_a_kept_file_is_sent_without_a_download
    sent = []
    texts = run_job(file: @storage.all.first, path: @path, download: ->(_) { flunk }, send_file: ->(path, _) { sent << path })
    assert_equal ["📤 Sending to Laptop 0.00%:\n0 B / 1 B\na.mkv", "✅ Delivered to Laptop:\na.mkv (1 B)"], texts
    assert_equal [@path], sent
  end

  def test_a_kept_file_that_is_gone
    kept = @storage.all.first
    @storage.delete("ab12cd34")
    assert_equal ["❌ This file is not kept any more\na.mkv (1 B)"], run_job(file: kept, path: @path, download: ->(_) { flunk })
    assert_nil @worker.retry_failed(FakeStatus.new)
  end

  # Starts a worker whose downloads and deliveries wait until the test lets them go on.
  def start(**options)
    @worker = worker(**options)
    @thread = @worker.start
    yield
  ensure
    @thread&.each { |thread| thread.kill.join }
  end

  def add(name = "a.mkv", device = LAPTOP, chat: 1)
    FakeStatus.new(chat_id: chat).tap { |status| @worker.add(FILE.with(name: name, key: name), device, status) }
  end

  def test_queue_and_cancel
    stopped = 0
    download = lambda do |file|
      next @path if file.name == "c"

      sleep
    ensure
      stopped += 1 if file.name == "a"
    end
    start(download: download) do
      a, b, c = %w[a b c].map { |name| add(name) }
      wait_until { @worker.jobs.first[1] == "⬇️ Downloading 0.00%, then send to Laptop:\n0 B / 3.0 GB\na" }
      assert_equal [["a", "⬇️ Downloading 0.00%, then send to Laptop:\n0 B / 3.0 GB\na"], ["b", nil], ["c", nil]], @worker.jobs.map { |job, step| [job.file.name, step] }
      assert_empty c.texts # only the queue shows it

      assert @worker.cancel(@worker.jobs[1][0].id, by: 1)
      assert_equal "🛑 Cancelled:\nb (3.0 GB)", b.texts.last
      assert_nil @worker.cancel("unknown", by: 1)
      running = @worker.jobs[0][0].id
      assert @worker.cancel(running, by: 1)
      wait_until { a.texts.last == "🛑 Cancelled:\na (3.0 GB)" && c.texts.last.to_s.start_with?("✅") }
      assert_equal 1, stopped
      wait_until { @worker.jobs.empty? }
      assert_nil @worker.cancel(running, by: 1)
      assert_nil @worker.retry_failed(FakeStatus.new)
    end
  end

  # A file without a device.
  def ask(name, message_id, chat: 1)
    FakeStatus.new(message_id, chat_id: chat).tap { |status| @worker.add(FILE.with(name: name, key: name), nil, status, buttons: :asking) }
  end

  # Downloads that end when the test says so. Returns the names in their order.
  def downloads(started)
    @release = Queue.new
    lambda do |file|
      started << file.name
      @release.pop
      File.join(@staging, format("%08x", started.size), file.name).tap do |path|
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, "x")
      end
    end
  end

  def test_downloads_go_on_while_nobody_chooses
    started = []
    sent = []
    start(download: downloads(started), send_file: ->(path, _) { sent << File.basename(path) }) do
      a = ask("a", 1)
      b = ask("b", 2)
      assert_equal "📥 New file:\nb (3.0 GB)\n\nWaiting to download, after 1 other file\nWhere should it go?", b.texts.first
      wait_until { a.texts.last == "⬇️ Downloading 0.00%:\n0 B / 3.0 GB\na\n\nWhere should it go?" }
      assert_equal :asking, a.buttons
      @release << 1
      wait_until { started == %w[a b] }
      assert_equal ["✅ Downloaded:\na (3.0 GB)\n\nChoose a device for it in /files", nil, :result], [a.texts.last, a.buttons, a.keep]
      assert @worker.kept?(1)
      assert_nil @worker.asking(1)
      assert_empty sent

      # "a" is here, so it does not wait for the download of "b".
      file = @storage.all.find { |kept| kept.name == "a" }
      @worker.add(file, LAPTOP, again = FakeStatus.new, path: file.path)
      wait_until { again.texts.last.to_s.start_with?("✅ Delivered") }
      assert_equal %w[a], sent
      refute @worker.kept?(2)
    end
  end

  def test_first_come_first_served_for_one_device
    started = []
    sent = []
    start(download: downloads(started), send_file: ->(path, _) { sent << File.basename(path) }) do
      a, b, c = %w[a b c].map { |name| add(name) }
      wait_until { started == %w[a] }
      assert_equal [%w[b a], %w[c b]], reasons
      sleep 0.1
      assert_equal %w[a], started
      3.times { @release << 1 }
      wait_until { [a, b, c].all? { |status| status.texts.last.to_s.start_with?("✅ Delivered") } }
      assert_equal [%w[a b c]] * 2, [started, sent]
    end
  end

  def running = @worker.jobs.select { |_job, step| step }.map { |job, _step| job.file.name }

  # The names of the waiting files, and what they wait for.
  def reasons
    @worker.jobs.reject { |_job, step, _reason| step }.map { |job, _step, reason| [job.file.name, reason.is_a?(Symbol) ? reason : reason&.file&.name] }
  end

  def devices(count) = (1..count).map { |number| LAPTOP.with(id: "d#{number}", tailscale_name: "d#{number}") }

  def test_a_small_file_does_not_wait_for_another_device
    start(download: ->(file) { file.name == "large" ? sleep : @path }) do
      add("large")
      same = add("same")
      small = add("small", TV)
      wait_until { small.texts.last.to_s.start_with?("✅ Delivered to TV") }
      assert_equal [%w[same large]], reasons
      assert_empty same.texts
      assert_equal %w[large], running
    end
  end

  def test_not_more_than_three_at_the_same_time
    start(download: downloads(started = [])) do
      devices(5).each { |device| add(device.id, device) }
      wait_until { started.size == 3 }
      assert_equal [["d4", :any], ["d5", :any]], reasons
      sleep 0.1
      assert_equal %w[d1 d2 d3], running
      @release << 1
      wait_until { started.size == 4 }
      assert_includes running, "d4"
      4.times { @release << 1 }
      wait_until { @worker.jobs.empty? }
    end
  end

  def test_two_senders_do_not_wait_for_each_other
    start(download: downloads(started = [])) do
      ask("a", 1, chat: 1)
      ask("b", 2, chat: 1)
      ask("c", 3, chat: 2)
      wait_until { started.sort == %w[a c] }
      assert_equal %w[a c], running
    end
  end

  def test_the_device_lets_a_waiting_file_start
    start(download: downloads(started = [])) do
      ask("a", 1)
      ask("b", 2)
      ask("c", 3)
      wait_until { started == %w[a] }
      @worker.choose(@worker.asking(3), TV) # another device than "a", so nothing to wait for
      wait_until { started == %w[a c] }
      @worker.choose(@worker.asking(1), LAPTOP) # "b" was behind "a"
      wait_until { started == %w[a c b] }
    end
  end

  def test_one_device_gets_one_file_at_a_time
    now = most = 0
    lock = Mutex.new
    send_file = lambda do |_path, _device|
      lock.synchronize { most = [most, now += 1].max }
      sleep 0.05
      lock.synchronize { now -= 1 }
    end
    start(download: downloads(started = []), send_file: send_file) do
      statuses = [ask("a", 1, chat: 1), ask("b", 2, chat: 2)]
      wait_until { started.size == 2 }
      [1, 2].each { |id| @worker.choose(@worker.asking(id), LAPTOP) }
      2.times { @release << 1 }
      wait_until { statuses.all? { |status| status.texts.last.to_s.start_with?("✅ Delivered") } }
      assert_equal 1, most
    end
  end

  def test_the_same_telegram_file_is_not_downloaded_twice_at_once
    start(download: downloads(started = [])) do
      add("a", LAPTOP)
      add("a", TV)
      wait_until { started.size == 1 }
      sleep 0.1
      assert_equal 1, started.size
      @release << 1
      wait_until { started.size == 2 }
    end
  end

  def test_retry_belongs_to_the_chat
    start(download: ->(_) { raise OkuriPetti::TelegramDownload::Error, "gone" }) do
      add("a", chat: 1)
      add("b", TV, chat: 2)
      wait_until { @worker.jobs.empty? }
      assert_nil @worker.retry_failed(FakeStatus.new(chat_id: 3))
      assert_equal "a", @worker.retry_failed(FakeStatus.new(chat_id: 1)).file.name
      assert_equal "b", @worker.retry_failed(FakeStatus.new(chat_id: 2)).file.name
    end
  end

  def test_old_files_are_deleted_only_while_no_download_runs
    half = File.join(@staging, ".ab12cd35") # of a running web download
    download = lambda do |file|
      next @path if file.name == "b"

      FileUtils.mkdir_p(half)
      @release.pop
      @path
    end
    @release = Queue.new
    start(download: download) do
      add("a")
      wait_until { File.exist?(half) }
      b = add("b", TV)
      wait_until { b.texts.last.to_s.start_with?("✅") && @worker.jobs.size == 1 }
      assert File.exist?(half)
      @release << 1
      wait_until { !File.exist?(half) }
    end
  end

  def test_running_downloads_keep_their_space
    disk = OkuriPetti::Disk.new([])
    disk.define_singleton_method(:free) { 1000 }
    disk.reserve(600) do |space| # 660 with the margin
      assert_equal 340, disk.available
      assert_raises(OkuriPetti::Disk::NotEnoughSpace) { disk.reserve(500) { flunk } }
      space.used = 500
      disk.reserve(500) { assert_equal 290, disk.available }
      disk.reserve(nil) { assert_equal 840, disk.available }
    end
    assert_equal 1000, disk.available
  end

  def test_cancel_without_a_device
    started = []
    start(download: downloads(started)) do
      a = ask("a", 1)
      b = ask("b", 2)
      wait_until { started == %w[a] }
      [2, 1].each { |id| assert @worker.cancel(@worker.asking(id).id, by: 1) }
      wait_until { [a, b].map { |status| status.texts.last } == ["🛑 Cancelled:\na (3.0 GB)", "🛑 Cancelled:\nb (3.0 GB)"] }
      wait_until { @worker.jobs.empty? }
      assert_equal %w[a], started
    end
  end

  MINE = LAPTOP.with(owner: "Anu", owner_id: 1)
  THEIRS = TV.with(owner: "Binu", owner_id: 2)

  # Who of the users 1, 2 and 3 may cancel a file, which runs or waits behind another one.
  def cancellers(device, sender:, waits: false)
    [1, 2, 3].select do |user|
      result = nil
      start(download: ->(_file) { sleep }) do
        add("first", device, chat: sender) if waits
        add("a", device, chat: sender)
        wait_until { running.size == 1 }
        job, step = @worker.jobs.last
        assert_equal waits, step.nil?
        result = @worker.cancel(job.id, by: user)
        assert_equal result != :refused, job.cancellable_by?(user)
        assert_equal result == :refused, @worker.jobs.any? { |other,| other.equal?(job) }
      end
      result != :refused
    end
  end

  def test_only_the_sender_and_the_owner_of_the_device_can_cancel
    [false, true].each do |waits|
      assert_equal [1], cancellers(MINE, sender: 1, waits: waits)
      assert_equal [1, 2], cancellers(THEIRS, sender: 1, waits: waits)
      assert_equal [1, 2], cancellers(MINE, sender: 2, waits: waits)
      assert_equal [2], cancellers(THEIRS, sender: 2, waits: waits)
      assert_equal [1], cancellers(THEIRS.with(owner_id: nil), sender: 1, waits: waits) # no id in devices.yaml
      assert_equal [2], cancellers(nil, sender: 2, waits: waits) # no device yet
    end
  end

  def test_nobody_is_no_owner
    refute OkuriPetti::Worker::Job.new(status: FakeStatus.new, device: LAPTOP).cancellable_by?(nil)
  end

  def test_the_sender_sees_that_the_owner_of_the_device_cancelled
    start(download: ->(_file) { sleep }) do
      a, b = %w[a b].map { |name| add(name, THEIRS, chat: 1) }
      wait_until { running == %w[a] }
      @worker.jobs.map(&:first).reverse_each { |job| @worker.cancel(job.id, by: 2) }
      wait_until { a.texts.last == "🛑 Cancelled by Binu:\na (3.0 GB)" }
      assert_equal "🛑 Cancelled by Binu:\nb (3.0 GB)", b.texts.last
    end
    start(send_file: ->(_path, _device) { sleep }) do
      status = add("a", THEIRS, chat: 1)
      wait_until { @worker.jobs.first&.at(1).to_s.start_with?("📤") }
      @worker.cancel(@worker.jobs[0][0].id, by: 2)
      wait_until { status.texts.last == "🛑 Cancelled by Binu:\na (3.0 GB)\n\nThe file is kept, see /files" }
    end
  end

  def test_retry_asks_again
    start(download: ->(_) { raise OkuriPetti::TelegramDownload::Error, "gone" }) do
      a = ask("a", 1)
      wait_until { a.texts.last.to_s.start_with?("❌") && @worker.jobs.empty? }
      @worker.retry_failed(again = FakeStatus.new(2))
      assert_match "Where should it go?", again.texts.first
    end
  end

  def test_a_cancel_while_sending_keeps_the_file
    start(send_file: ->(_path, _device) { sleep }) do
      status = add
      wait_until { @worker.jobs.first&.at(1).to_s.start_with?("📤") }
      @worker.cancel(@worker.jobs[0][0].id, by: 1)
      assert_empty @worker.jobs # at once, for /status
      wait_until { status.texts.last == "🛑 Cancelled:\na.mkv (3.0 GB)\n\nThe file is kept, see /files" }
      assert_equal 1, @storage.all.size
    end
  end

  def test_retry_sends_the_same_file_again
    downloads = 0
    online = false
    send_file = ->(_path, _device) { raise OkuriPetti::Taildrop::Error, "offline" unless online }
    start(download: ->(_) { downloads += 1; @path }, send_file: send_file) do
      status = add
      wait_until { status.texts.last.to_s.start_with?("❌") && @worker.jobs.empty? }
      online = true
      assert @worker.retry_failed(again = FakeStatus.new)
      wait_until { again.texts.last.to_s.start_with?("✅") }
      assert_equal 1, downloads
      assert_nil @worker.retry_failed(FakeStatus.new)
    end
  end

  def test_retry_downloads_again_when_there_is_no_file
    works = false
    start(download: ->(_) { works ? @path : raise(OkuriPetti::TelegramDownload::Error, "gone") }) do
      status = add
      wait_until { status.texts.last.to_s.start_with?("❌") && @worker.jobs.empty? }
      works = true
      @worker.retry_failed(again = FakeStatus.new)
      wait_until { again.texts.last.to_s.start_with?("✅") }
    end
  end

  def test_a_cancelled_download_that_goes_on
    file = nil
    download = ->(found) { (file = found) && sleep }
    download.define_singleton_method(:cancelled) { [file].compact }
    start(download: download) do
      a = add("a")
      b = add("b")
      wait_until { file && @worker.jobs.size == 2 }
      @worker.jobs.reverse_each { |job,| @worker.cancel(job.id, by: 1) }
      wait_until { [a, b].all? { |status| status.texts.last.to_s.start_with?("🛑") } }
      assert_equal "🛑 Cancelled:\nb (3.0 GB)", b.texts.last # it never started
      assert_equal "🛑 Cancelled:\na (3.0 GB)\n\nTelegram still downloads it in the background, see /status", a.texts.last
      assert_equal ["a"], @worker.background.map(&:name)
    end
  end

  def test_the_space_for_downloads_in_the_background
    asked = []
    disk = OkuriPetti::Disk.new([], background: ->(file) { (asked << file) && (file == :same ? 0 : 500) })
    disk.define_singleton_method(:free) { 1000 }
    assert_equal 500, disk.available
    assert_raises(OkuriPetti::Disk::NotEnoughSpace) { disk.reserve(600, file: :other) { flunk } }
    disk.reserve(600, file: :same) { nil }
    assert_equal [nil, :other, :same], asked
  end

  def test_real_disk
    assert_operator OkuriPetti::Disk.new(["/", "/tmp"]).free, :>, 0
  end
end
