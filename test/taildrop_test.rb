require_relative "test_helper"
require_relative "../lib/teletail/devices"
require_relative "../lib/teletail/taildrop"

# Runs against a small script that stands in for the tailscale command.
class TaildropTest < Minitest::Test
  PEERS = {
    a: { DNSName: "my-laptop.tail1.ts.net.", HostName: "other", Online: true, TailscaleIPs: ["100.1.1.1"], NoFileSharingReason: "" },
    b: { DNSName: "ipad.tail1.ts.net.", Online: false, TailscaleIPs: ["100.1.1.2"] },
    d: { DNSName: "gone.tail1.ts.net.", Online: true, TailscaleIPs: ["100.1.1.4"] },
    c: { DNSName: "friend.tail1.ts.net.", Online: true, TailscaleIPs: ["100.1.1.3"], NoFileSharingReason: "owned by other user" }
  }.freeze

  def setup = @dir = Dir.mktmpdir
  def teardown = FileUtils.rm_rf(@dir)

  def taildrop(copy: "true", state: "Running", **options)
    File.write(File.join(@dir, "status.json"), JSON.generate(BackendState: state, Peer: PEERS))
    command = File.join(@dir, "tailscale")
    File.write(command, "#!/bin/sh\nif [ \"$1\" = status ]; then cat #{@dir}/status.json; exit; fi\nif [ \"$1\" = ping ]; then [ \"$5\" != 100.1.1.4 ]; exit; fi\necho \"$@\" > #{@dir}/args\n#{copy}\n")
    File.chmod(0o755, command)
    TeleTail::Taildrop.new(command: command, **options)
  end

  def device(name) = TeleTail::Devices::Device.new(id: "d", label: "Device", tailscale_name: name)

  def failure(name = "my-laptop", **options)
    assert_raises(TeleTail::Taildrop::Error) { taildrop(**options).send_file("/a b.mkv", device(name)) }.message
  end

  def test_sends_and_reports_progress
    seen = []
    copy = 'printf "\r50%% off.mkv "; sleep 0.2; printf "\r50%% off.mkv 1MiB 3MiB/s 10.50%% ETA"; sleep 0.2; printf "\r50%% off.mkv 9MiB 3MiB/s 99.99%% ETA"'
    taildrop(copy: copy).send_file("/a b.mkv", device("My-Laptop")) { |percent| seen << percent }
    assert_equal [10, 99], seen
    assert_equal "file cp --update-interval=3s /a b.mkv 100.1.1.1:", File.read(File.join(@dir, "args")).strip
  end

  def test_reasons
    assert_equal "Device is offline", failure("ipad")
    assert_equal "Device does not answer. Is it on, with Tailscale connected?", failure("gone")
    assert_equal "Device (tv) is not in your Tailscale network", failure("tv")
    assert_equal "Device cannot receive files: owned by other user", failure("friend")
    assert_match "not logged in", failure(state: "NeedsLogin")
    assert_equal "the file: gone", failure(copy: 'printf "/a b.mkv: gone\n"; exit 1')
    assert_equal "no such thing", failure(copy: 'printf "# warning: trying anyway\nno such thing\n"; exit 1')
  end

  def test_a_device_that_disappears_does_not_block_the_queue
    assert_equal "the device stopped answering at 5%", failure(copy: 'printf "5.0%% ETA -"; exec sleep 60', stall_limit: 1)
  end

  def test_a_cancel_stops_the_command
    sender = taildrop(copy: "echo $$ > #{@dir}/pid; exec sleep 60")
    thread = Thread.new { sender.send_file("/a b.mkv", device("my-laptop")) }
    thread.report_on_exception = false
    pid = wait_until { File.exist?("#{@dir}/pid") && File.read("#{@dir}/pid")[/\d+/] }.to_i
    thread.raise(Interrupt)
    assert_raises(Interrupt) { thread.join }
    assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
  end

  def test_online
    assert_equal [true, false, false, false], taildrop.online(%w[my-laptop ipad tv gone].map { |name| device(name) }).values
  end
end
