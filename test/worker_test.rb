require_relative "test_helper"
require_relative "../lib/teletail/devices"
require_relative "../lib/teletail/incoming_file"
require_relative "../lib/teletail/worker"

class WorkerTest < Minitest::Test
  FILE = TeleTail::IncomingFile.new(id: "x", name: "a.mkv", size: 3_000_000_000)
  LAPTOP = TeleTail::Devices::Device.new(id: "laptop", label: "Laptop", tailscale_name: "my-laptop")

  def setup
    @staging = Dir.mktmpdir
    @path = File.join(@staging, "ab12", "a.mkv")
    FileUtils.mkdir_p(File.dirname(@path))
    File.write(@path, "x")
  end

  def teardown = FileUtils.rm_rf(@staging)

  def run_job(download: ->(_file) { @path }, send_file: ->(_path, _device) {}, free: 10**12)
    disk = TeleTail::Disk.new([])
    disk.define_singleton_method(:free) { free }
    taildrop = Object.new
    taildrop.define_singleton_method(:send_file, &send_file)
    status = FakeStatus.new
    worker = TeleTail::Worker.new(download: download, disk: disk, taildrop: taildrop, logger: SILENT)
    worker.run(TeleTail::Worker::Job.new(file: FILE, device: LAPTOP, status: status))
    status.texts
  end

  def test_all_steps
    texts = run_job(download: ->(_file, &progress) { progress.call(1_260_000_000); @path },
                    send_file: ->(_path, _device, &progress) { progress.call(70) })
    assert_equal ["🔎 Checking: a.mkv (3.0 GB)", "⬇️ Downloading: a.mkv (3.0 GB)", "⬇️ Downloading 42%: a.mkv (3.0 GB)",
                  "📤 Sending to Laptop: a.mkv (3.0 GB)", "📤 Sending to Laptop 70%: a.mkv (3.0 GB)",
                  "✅ Delivered to Laptop: a.mkv (3.0 GB)"], texts
    assert_empty Dir.children(@staging)
  end

  def test_no_space_means_no_download
    texts = run_job(download: ->(_) { flunk }, free: 3_100_000_000)
    assert_equal "❌ Not enough space: need 3.3 GB, have 3.1 GB", texts.last
  end

  def test_failed_download_tells_where_it_stopped_and_sends_nothing
    texts = run_job(download: ->(_file, &progress) { progress.call(300_000_000); raise TeleTail::TelegramDownload::Error, "gone" },
                    send_file: ->(*) { flunk })
    assert_equal "❌ Download failed at 10%: gone", texts.last
  end

  def test_failed_delivery_keeps_the_file
    texts = run_job(send_file: ->(*) { raise TeleTail::Taildrop::Error, "Laptop is offline" })
    assert_equal "❌ Not delivered: Laptop is offline\n\nThe file is kept on the home machine in data/staging/ab12", texts.last
    assert File.exist?(@path)
  end

  def test_real_disk
    assert_operator TeleTail::Disk.new(["/", "/tmp"]).free, :>, 0
  end
end
