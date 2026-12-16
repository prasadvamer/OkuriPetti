require_relative "test_helper"
require_relative "../lib/okuripetti/devices"
require_relative "../lib/okuripetti/incoming_file"
require_relative "../lib/okuripetti/worker"

class WorkerTest < Minitest::Test
  FILE = OkuriPetti::IncomingFile.new(id: "x", name: "a.mkv", size: 3_000_000_000)
  LAPTOP = OkuriPetti::Devices::Device.new(id: "laptop", label: "Laptop", tailscale_name: "my-laptop")

  def setup
    @staging = Dir.mktmpdir
    @storage = OkuriPetti::Storage.new(@staging, settings: NoWaiting, logger: SILENT)
    @path = File.join(@staging, "ab12cd34", "a.mkv")
    FileUtils.mkdir_p(File.dirname(@path))
    File.write(@path, "x")
  end

  def teardown = FileUtils.rm_rf(@staging)

  def worker(web: nil, download: ->(_file) { @path }, send_file: ->(_path, _device) {}, free: 10**12)
    disk = OkuriPetti::Disk.new([])
    disk.define_singleton_method(:free) { free }
    taildrop = Object.new
    taildrop.define_singleton_method(:send_file, &send_file)
    OkuriPetti::Worker.new(download: download, web: web, disk: disk, taildrop: taildrop, storage: @storage, logger: SILENT)
  end

  def run_job(file: FILE, path: nil, **options)
    @status = status = FakeStatus.new
    @worker = worker(**options)
    @worker.run(OkuriPetti::Worker::Job.new(file: file, device: LAPTOP, status: status, path: path))
    status.texts
  end

  def test_all_steps
    texts = run_job(download: ->(_file, &progress) { progress.call(1_260_000_000); @path },
                    send_file: ->(_path, _device, &progress) { progress.call(70) })
    assert_equal ["🔎 Checking:\na.mkv (3.0 GB)", "⬇️ 0.00%: 0 B / 3.0 GB\na.mkv", "⬇️ 42.00%: 1.3 GB / 3.0 GB\na.mkv",
                  "📤 Sending to Laptop 0.00%: 0 B / 3.0 GB\na.mkv", "📤 Sending to Laptop 70.00%: 2.1 GB / 3.0 GB\na.mkv",
                  "✅ Delivered to Laptop:\na.mkv (3.0 GB)"], texts
    assert_equal [[@path, ["Laptop"]]], @storage.all.map { |file| [file.path, file.devices] }
    assert_equal :result, @status.keep
  end

  def test_the_progress_with_the_question
    half = ->(_file, &progress) { progress.call(1_500_000_000); sleep }
    start(download: half) do
      a = ask("a", 1)
      wait_until { a.texts.last == "⬇️ 50.00%: 1.5 GB / 3.0 GB\na\n\nWhere should it go?" }
      assert_equal "⬇️ 50.00%: 1.5 GB / 3.0 GB\na", @worker.jobs[0][1] # for /status
    end
  end

  def test_long_names_can_break_in_every_message
    shown = []
    status = FakeStatus.new
    status.define_singleton_method(:show) { |text, **| shown << text }
    worker(download: ->(_file, &progress) { progress.call(1); @path }, send_file: ->(_path, _device, &progress) { progress.call(1) })
      .run(OkuriPetti::Worker::Job.new(file: FILE.with(name: "a_b.mkv"), device: LAPTOP, status: status))
    assert_equal 6, shown.size
    shown.each { |text| assert_includes text, "\na_\u200Bb.\u200Bmkv" }
  end

  def test_the_owner_is_shown
    status = FakeStatus.new
    worker.tap { |found| found.add(FILE, LAPTOP.with(owner: "Anu"), status) }
    assert_equal "📥 For Anu's Laptop:\na.mkv (3.0 GB)", status.texts.last
  end

  def test_no_space_means_no_download
    texts = run_job(download: ->(_) { flunk }, free: 3_100_000_000)
    assert_equal "❌ Not enough space: need 3.3 GB, have 3.1 GB\n\nDelete a kept file with /files, then send /retry", texts.last
  end

  def test_failed_download_tells_where_it_stopped_and_sends_nothing
    texts = run_job(download: ->(_file, &progress) { progress.call(300_000_000); raise OkuriPetti::TelegramDownload::Error, "gone" },
                    send_file: ->(*) { flunk })
    assert_equal "❌ Download failed at 10.00%: gone", texts.last
  end

  def test_failed_delivery_keeps_the_file
    texts = run_job(send_file: ->(*) { raise OkuriPetti::Taildrop::Error, "Laptop is offline" })
    assert_equal "❌ Not delivered: Laptop is offline\n\nThe file is kept. /retry sends it again.", texts.last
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
    assert_equal ["🔎 Checking:\nlink", "⬇️ 0.00%: 0 B / 5.0 MB\na.zip", "⬇️ 20.00%: 1.0 MB / 5.0 MB\na.zip",
                  "📤 Sending to Laptop 0.00%: 0 B / 5.0 MB\na.zip", "✅ Delivered to Laptop:\na.zip (5.0 MB)"], texts
  end

  def test_bad_link
    web = Object.new
    web.define_singleton_method(:check) { |_link| raise OkuriPetti::WebDownload::Error, "HTTP 404 Not Found" }
    assert_equal "❌ Link failed: HTTP 404 Not Found", run_job(file: LINK, web: web).last
  end

  def test_a_kept_file_is_sent_without_a_download
    sent = []
    texts = run_job(file: @storage.all.first, path: @path, download: ->(_) { flunk }, send_file: ->(path, _) { sent << path })
    assert_equal ["📤 Sending to Laptop 0.00%: 0 B / 1 B\na.mkv", "✅ Delivered to Laptop:\na.mkv (1 B)"], texts
    assert_equal [@path], sent
  end

  def test_a_kept_file_that_is_gone
    kept = @storage.all.first
    @storage.delete("ab12cd34")
    assert_equal ["❌ This file is not kept any more"], run_job(file: kept, path: @path, download: ->(_) { flunk })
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

  def add(name = "a.mkv")
    FakeStatus.new.tap { |status| @worker.add(FILE.with(name: name), LAPTOP, status) }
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
      wait_until { @worker.jobs.first[1] == "⬇️ 0.00%: 0 B / 3.0 GB\na" }
      assert_equal [["a", "⬇️ 0.00%: 0 B / 3.0 GB\na"], ["b", nil], ["c", nil]], @worker.jobs.map { |job, step| [job.file.name, step] }
      assert_equal "📥 For Laptop:\nc (3.0 GB)\n\nWaiting for 2 other files", c.texts.first

      assert @worker.cancel(@worker.jobs[1][0].id)
      assert_equal "🛑 Cancelled", b.texts.last
      assert_nil @worker.cancel("unknown")
      running = @worker.jobs[0][0].id
      assert @worker.cancel(running)
      wait_until { a.texts.last == "🛑 Cancelled" && c.texts.last.start_with?("✅") }
      assert_equal 1, stopped
      wait_until { @worker.jobs.empty? }
      assert_nil @worker.cancel(running)
      assert_nil @worker.retry_failed(FakeStatus.new)
    end
  end

  # A file without a device.
  def ask(name, message_id)
    FakeStatus.new(message_id).tap { |status| @worker.add(FILE.with(name: name), nil, status, buttons: :asking) }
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
      assert_equal "📥 New file:\nb (3.0 GB)\n\nWaiting for 1 other file\nWhere should it go?", b.texts.first
      wait_until { a.texts.last == "⬇️ 0.00%: 0 B / 3.0 GB\na\n\nWhere should it go?" }
      assert_equal :asking, a.buttons
      @release << 1
      wait_until { started == %w[a b] }
      assert_equal ["✅ Downloaded:\na (3.0 GB)\n\nSend it with /files", nil, :result], [a.texts.last, a.buttons, a.keep]
      assert @worker.kept?(1)
      assert_nil @worker.asking(1)
      assert_empty sent

      # "a" is here, so it does not wait for the download of "b".
      file = @storage.all.find { |kept| kept.name == "a" }
      @worker.add(file, LAPTOP, again = FakeStatus.new, path: file.path)
      wait_until { again.texts.last.start_with?("✅ Delivered") }
      assert_equal %w[a], sent
      refute @worker.kept?(2)
    end
  end

  def test_first_come_first_served_also_with_a_device
    started = []
    sent = []
    start(download: downloads(started), send_file: ->(path, _) { sent << [File.basename(path), started.dup] }) do
      _a, b, _c, d = %w[a b c d].each_with_index.map { |name, index| ask(name, index + 1) }
      wait_until { started == %w[a] }
      assert @worker.choose(@worker.asking(4), LAPTOP)
      assert_equal "📥 For Laptop:\nd (3.0 GB)\n\nWaiting for 3 other files", d.texts.last
      assert_nil d.buttons
      assert_equal %w[a b c d], @worker.jobs.map { |job, _step| job.file.name }
      @release << 1
      wait_until { started == %w[a b] }
      assert @worker.choose(@worker.asking(2), LAPTOP)
      assert_nil b.buttons
      assert_equal "⬇️ 0.00%: 0 B / 3.0 GB\nb", b.texts.last
      3.times { @release << 1 }
      wait_until { d.texts.last.start_with?("✅ Delivered") }
      assert_equal [["b", %w[a b]], ["d", %w[a b c d]]], sent
    end
  end

  def test_cancel_without_a_device
    started = []
    start(download: downloads(started)) do
      a = ask("a", 1)
      b = ask("b", 2)
      wait_until { started == %w[a] }
      [2, 1].each { |id| assert @worker.cancel(@worker.asking(id).id) }
      wait_until { [a, b].all? { |status| status.texts.last == "🛑 Cancelled" } }
      wait_until { @worker.jobs.empty? }
      assert_equal %w[a], started
    end
  end

  def test_retry_asks_again
    start(download: ->(_) { raise OkuriPetti::TelegramDownload::Error, "gone" }) do
      a = ask("a", 1)
      wait_until { a.texts.last.start_with?("❌") && @worker.jobs.empty? }
      @worker.retry_failed(again = FakeStatus.new(2))
      assert_match "Where should it go?", again.texts.first
    end
  end

  def test_a_cancel_while_sending_keeps_the_file
    start(send_file: ->(_path, _device) { sleep }) do
      status = add
      wait_until { @worker.jobs.first&.last.to_s.start_with?("📤") }
      @worker.cancel(@worker.jobs[0][0].id)
      wait_until { status.texts.last == "🛑 Cancelled\n\nThe file is kept, see /files" }
      assert_equal 1, @storage.all.size
    end
  end

  def test_retry_sends_the_same_file_again
    downloads = 0
    online = false
    send_file = ->(_path, _device) { raise OkuriPetti::Taildrop::Error, "offline" unless online }
    start(download: ->(_) { downloads += 1; @path }, send_file: send_file) do
      status = add
      wait_until { status.texts.last.start_with?("❌") && @worker.jobs.empty? }
      online = true
      assert @worker.retry_failed(again = FakeStatus.new)
      wait_until { again.texts.last.start_with?("✅") }
      assert_equal 1, downloads
      assert_nil @worker.retry_failed(FakeStatus.new)
    end
  end

  def test_retry_downloads_again_when_there_is_no_file
    works = false
    start(download: ->(_) { works ? @path : raise(OkuriPetti::TelegramDownload::Error, "gone") }) do
      status = add
      wait_until { status.texts.last.start_with?("❌") && @worker.jobs.empty? }
      works = true
      @worker.retry_failed(again = FakeStatus.new)
      wait_until { again.texts.last.start_with?("✅") }
    end
  end

  def test_real_disk
    assert_operator OkuriPetti::Disk.new(["/", "/tmp"]).free, :>, 0
  end
end
