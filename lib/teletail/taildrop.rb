require "json"
require "open3"
require "pty"

module TeleTail
  # Sends files to a device with the tailscale command. It talks to the tailscale
  # container through a shared socket.
  class Taildrop
    class Error < StandardError; end

    # When a device disappears during a transfer, tailscale waits forever.
    STALL_LIMIT = 180

    def initialize(command: "tailscale", stall_limit: STALL_LIMIT)
      @command = command
      @stall_limit = stall_limit
    end

    # Raises an Error with the reason when the device cannot receive a file now.
    def check(device)
      peer = find(peers, device)
      raise Error, "#{device.title} (#{device.tailscale_name}) is not in your Tailscale network" unless peer
      raise Error, "#{device.title} is offline" unless peer["Online"]

      reason = peer["NoFileSharingReason"].to_s
      raise Error, "#{device.title} cannot receive files: #{reason}" unless reason.empty?
      raise Error, "#{device.title} does not answer. Is it on, with Tailscale connected?" unless answers?(peer, tries: 3)

      peer
    end

    # { device => true or false }
    def online(devices)
      all = peers
      devices.map do |device|
        peer = find(all, device)
        Thread.new { [device, peer ? peer["Online"] && answers?(peer) : false] }
      end.to_h(&:value)
    end

    # Calls the block with the percentage.
    def send_file(path, device, &progress)
      address = check(device)["TailscaleIPs"].first
      # tailscale shows its progress only in a terminal, so we give it one.
      PTY.spawn(@command, "file", "cp", "--update-interval=3s", path, "#{address}:") do |output, _input, pid|
        text = follow(output, &progress)
        status = Process.wait2(pid).last
        pid = nil
        raise Error, reason(text).gsub(path, "the file").gsub(File.basename(path), "the file") unless status.success?
      ensure
        stop(pid) if pid
      end
    end

    private

    # "Online" stays true for some minutes after a device has gone. So we also ask the
    # device itself, at the address where it receives files.
    def answers?(peer, tries: 1)
      _output, status = Open3.capture2e(@command, "ping", "--peerapi", "--c=#{tries}", "--timeout=5s", peer["TailscaleIPs"].first)
      status.success?
    end

    def peers
      output, error, status = Open3.capture3(@command, "status", "--json")
      state = status.success? ? JSON.parse(output) : {}
      case state["BackendState"]
      when "Running" then (state["Peer"] || {}).values
      when "NeedsLogin" then raise Error, "Tailscale is not logged in, see \"Tailscale login\" in README.md"
      when nil then raise Error, "Tailscale does not answer: #{error.strip.lines.first&.strip}"
      else raise Error, "Tailscale is not ready (#{state['BackendState']})"
      end
    end

    # The name on the Machines page is the first part of the DNS name.
    def find(peers, device)
      name = device.tailscale_name.downcase
      peers.find { |peer| peer["DNSName"].to_s.downcase.then { |dns| dns.split(".").first == name || dns.chomp(".") == name } }
    end

    # Reads until the command ends. Returns the end of its output.
    def follow(output)
      text = +""
      percent = nil
      moved_at = clock
      loop do
        if output.wait_readable(1)
          text << output.readpartial(4096).scrub("")
          text = text[-2000..] if text.size > 2000
          now = text.scan(/([\d.]+)%\s+ETA/).last&.first&.to_i
          if now && now != percent
            percent = now
            moved_at = clock
            yield percent if block_given?
          end
        end
        raise Error, "the device stopped answering at #{percent || 0}%" if clock - moved_at > @stall_limit
      end
    rescue Errno::EIO, EOFError # the command has ended
      text
    end

    def reason(text)
      line = text.gsub(/\e\[[\d;]*[A-Za-z]/, "").split(/[\r\n]+/).map(&:strip).reject { |part| part.empty? || part.start_with?("#") }.last
      line || "tailscale gave no reason"
    end

    def stop(pid)
      Process.kill("KILL", pid)
      Process.wait(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil # already gone
    end

    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
