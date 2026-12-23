require_relative "test_helper"
require_relative "../lib/okuripetti/devices"
require_relative "../lib/okuripetti/taildrop"

# Runs against a small script that stands in for the tailscale command.
class TaildropTest < Minitest::Test
  PEERS = {
    a: { ID: "n1", DNSName: "my-laptop.tail1.ts.net.", HostName: "other", Online: true, TailscaleIPs: ["100.1.1.1"], NoFileSharingReason: "" },
    b: { DNSName: "ipad.tail1.ts.net.", Online: false, TailscaleIPs: ["100.1.1.2"] },
    d: { DNSName: "gone.tail1.ts.net.", Online: true, TailscaleIPs: ["100.1.1.4"] },
    c: { DNSName: "friend.tail1.ts.net.", Online: true, TailscaleIPs: ["100.1.1.3"], NoFileSharingReason: "owned by other user" }
  }.freeze

  def setup = @dir = Dir.mktmpdir
  def teardown = FileUtils.rm_rf(@dir)

  def taildrop(copy: "true", events: "sleep 60", state: "Running", **options)
    File.write(File.join(@dir, "status.json"), JSON.generate(BackendState: state, Peer: PEERS))
    command = File.join(@dir, "tailscale")
    File.write(command, "#!/bin/sh\nif [ \"$1\" = status ]; then cat #{@dir}/status.json; exit; fi\nif [ \"$1\" = ping ]; then [ \"$5\" != 100.1.1.4 ]; exit; fi\nif [ \"$1\" = debug ]; then echo Connected.; #{events}; exit; fi\necho \"$@\" > #{@dir}/args\n#{copy}\n")
    File.chmod(0o755, command)
    OkuriPetti::Taildrop.new(command: command, interval: 0, busy_pause: 0, **options)
  end

  def device(name) = OkuriPetti::Devices::Device.new(id: "d", label: "Device", tailscale_name: name)

  def failure(name = "my-laptop", **options)
    assert_raises(OkuriPetti::Taildrop::Error) { taildrop(**options).send_file("/a b.mkv", device(name)) }.message
  end

  # What "tailscale debug watch-ipn" prints.
  def event(sent, name: "%5Ba%5D%20b.mkv", peer: "n1", **more)
    other = { PeerID: "n1", Name: name, DeclaredSize: 200, Sent: 180, Finished: false } # an older try
    file = { PeerID: peer, Name: name, DeclaredSize: 200, Sent: sent, Finished: false, **more }
    path = File.join(@dir, "event#{@events = @events.to_i + 1}")
    File.write(path, "#{JSON.pretty_generate(Version: "1", OutgoingFiles: [other, file])}\n")
    "cat #{path}; sleep 0.3; "
  end

  def test_sends_and_reports_progress
    seen = []
    events = event(1) + event(21) + event(200, Finished: true) + event(50, peer: "n2", name: "x") + "cat #{@dir}/status.json; sleep 60"
    taildrop(copy: "sleep 2", events: events).send_file("/[a] b.mkv", device("My-Laptop")) { |percent| seen << percent }
    assert_equal [0.5, 10.5], seen
    assert_equal "file cp /[a] b.mkv 100.1.1.1:", File.read(File.join(@dir, "args")).strip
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
    error = assert_raises(OkuriPetti::Taildrop::Error) do
      taildrop(copy: "exec sleep 60", events: "#{event(10)}sleep 60", stall_limit: 1).send_file("/[a] b.mkv", device("my-laptop"))
    end
    assert_equal "the device stopped answering at 5.00%", error.message
  end

  # As with a new version of tailscale that has other events.
  def test_without_progress_it_goes_on_while_the_device_answers
    taildrop(copy: "sleep 2.5", events: "true", stall_limit: 0.5).send_file("/a.mkv", device("my-laptop")) { flunk }
  end

  def test_tries_again_while_the_old_transfer_is_open
    busy = "echo x >> #{@dir}/tries; echo '409 Conflict: file already exists'; [ $(wc -l < #{@dir}/tries) -ge 3 ]"
    taildrop(copy: busy).send_file("/a.mkv", device("my-laptop"))
    assert_equal 3, File.readlines("#{@dir}/tries").size
    assert_match "still busy", failure(copy: "echo '409 Conflict: file already exists'; exit 1")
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

  def test_a_slow_transfer_goes_on
    seen = []
    events = (1..5).map { |sent| "#{event(sent, DeclaredSize: 10_000)}sleep 0.4; " }.join
    taildrop(copy: "sleep 4", events: "#{events}sleep 60", stall_limit: 1.5).send_file("/[a] b.mkv", device("my-laptop")) { |percent| seen << percent }
    assert_equal [0.01, 0.02, 0.03, 0.04, 0.05], seen
  end

  # A tailscale that never answers one of its commands. Returns the taildrop.
  def hanging(name)
    taildrop(status_limit: 0.5, ping_limit: 0.3).tap do
      script = File.join(@dir, "tailscale")
      File.write(script, File.read(script).sub("\n", "\nif [ \"$1\" = #{name} ]; then echo $$ >> #{@dir}/pids; exec sleep 60; fi\n"))
    end
  end

  def assert_no_process_left
    pids = File.readlines(File.join(@dir, "pids")).map(&:to_i)
    refute_empty pids
    pids.each { |pid| assert_raises(Errno::ESRCH) { Process.kill(0, pid) } }
  end

  def test_a_status_that_hangs
    source = hanging("status")
    [-> { source.online([device("my-laptop")]) }, -> { source.send_file("/a.mkv", device("my-laptop")) }].each do |call|
      assert_equal "Tailscale does not answer", assert_raises(OkuriPetti::Taildrop::Error, &call).message
    end
    assert_no_process_left
  end

  def test_a_ping_that_hangs
    source = hanging("ping")
    assert_equal [false], source.online([device("my-laptop")]).values
    assert_match "does not answer", assert_raises(OkuriPetti::Taildrop::Error) { source.send_file("/a.mkv", device("my-laptop")) }.message
    assert_no_process_left
  end

  def test_online
    assert_equal [true, false, false, false], taildrop.online(%w[my-laptop ipad tv gone].map { |name| device(name) }).values
  end
end
