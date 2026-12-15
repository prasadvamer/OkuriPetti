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
    assert_equal ["🔎 Checking:\na.mkv (3.0 GB)", "⬇️ Downloading:\na.mkv (3.0 GB)", "⬇️ Downloading 42.00%:\na.mkv\n\n1.3 GB of 3.0 GB",
                  "📤 Sending to Laptop:\na.mkv (3.0 GB)", "📤 Sending to Laptop 70.00%:\na.mkv\n\n2.1 GB of 3.0 GB",
                  "✅ Delivered to Laptop:\na.mkv (3.0 GB)"], texts
    assert_equal [[@path, true]], @storage.all.map { |file| [file.path, file.delivered] }
    assert_equal :result, @status.keep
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
    assert_equal ["🔎 Checking:\nlink", "⬇️ Downloading:\na.zip (5.0 MB)", "⬇️ Downloading 20.00%:\na.zip\n\n1.0 MB of 5.0 MB",
                  "📤 Sending to Laptop:\na.zip (5.0 MB)", "✅ Delivered to Laptop:\na.zip (5.0 MB)"], texts
  end

  def test_bad_link
    web = Object.new
    web.define_singleton_method(:check) { |_link| raise OkuriPetti::WebDownload::Error, "HTTP 404 Not Found" }
    assert_equal "❌ Link failed: HTTP 404 Not Found", run_job(file: LINK, web: web).last
  end

  def test_a_kept_file_is_sent_without_a_download
    sent = []
    texts = run_job(file: @storage.all.first, path: @path, download: ->(_) { flunk }, send_file: ->(path, _) { sent << path })
    assert_equal ["📤 Sending to Laptop:\na.mkv (1 B)", "✅ Delivered to Laptop:\na.mkv (1 B)"], texts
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
    @thread&.kill&.join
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
      wait_until { @worker.jobs.first[1] == "⬇️ Downloading" }
      assert_equal [["a", "⬇️ Downloading"], ["b", nil], ["c", nil]], @worker.jobs.map { |job, step| [job.file.name, step] }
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
