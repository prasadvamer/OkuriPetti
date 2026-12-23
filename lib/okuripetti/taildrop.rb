require "json"
require "open3"
require "uri"
require_relative "formats"

module OkuriPetti
  # Sends files to a device with the tailscale command. It talks to the tailscale
  # container through a shared socket.
  class Taildrop
    class Error < StandardError; end
    # Right after a cancel the device still has the old transfer open and refuses the file.
    class Busy < StandardError; end
    BUSY_TRIES = 6

    # When a device disappears during a transfer, tailscale waits forever. A slow network is
    # no reason to stop: 0.01% more is enough to go on.
    STALL_LIMIT = 180

    # interval: seconds between two calls of the progress block.
    # busy_pause: seconds before another try, see send_file.
    # status_limit: seconds that tailscale gets to tell its status. ping_limit: for each ping.
    def initialize(command: "tailscale", stall_limit: STALL_LIMIT, interval: 3, busy_pause: 10, status_limit: 10, ping_limit: 5)
      @command = command
      @stall_limit = stall_limit
      @interval = interval
      @busy_pause = busy_pause
      @status_limit = status_limit
      @ping_limit = ping_limit
    end

    # Raises an Error with the reason when the device cannot receive a file now.
    def check(device)
      peer = find(peers, device)
      raise Error, Formats.error(:not_in_network, device: device.title, tailscale_name: device.tailscale_name) unless peer
      raise Error, Formats.error(:offline, device: device.title) unless peer["Online"]

      reason = peer["NoFileSharingReason"].to_s
      raise Error, Formats.error(:cannot_receive, device: device.title, reason: reason) unless reason.empty?
      raise Error, Formats.error(:no_answer, device: device.title) unless answers?(peer, tries: 3)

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

    # Calls the block with the percentage, like 0.37.
    def send_file(path, device, &progress)
      tries = 0
      begin
        copy(path, check(device), &progress)
      rescue Busy
        raise Error, Formats.error(:busy, device: device.title) if (tries += 1) >= BUSY_TRIES

        sleep(@busy_pause)
        retry
      end
    end

    private

    def copy(path, peer, &progress)
      # "file cp" shows 0% all the time when the name has a space or a bracket (seen in 1.104).
      # So we take the progress from the events of tailscale itself.
      events = IO.popen([@command, "debug", "watch-ipn"], err: File::NULL)
      copy = IO.popen([@command, "file", "cp", path, "#{peer['TailscaleIPs'].first}:"], err: %i[child out])
      text = follow(copy, events, peer, File.basename(path), &progress)
      copy.close
      return if $?.success?
      raise Busy if text.include?("409 Conflict")

      raise Error, reason(text).gsub(path, "the file").gsub(File.basename(path), "the file")
    ensure
      [copy, events].each { |command| stop(command) if command && !command.closed? }
    end

    # "Online" stays true for some minutes after a device has gone. So we also ask the
    # device itself, at the address where it receives files.
    def answers?(peer, tries: 1)
      _output, status = Open3.capture2e(*limited((tries + 1) * @ping_limit), "ping", "--peerapi", "--c=#{tries}", "--timeout=#{@ping_limit}s",
                                       peer["TailscaleIPs"].first)
      status.success?
    end

    # tailscale can hang. After this many seconds it is stopped, which looks like any other failure.
    def limited(seconds) = ["timeout", "--kill-after=1", seconds.to_s, @command]

    def peers
      output, error, status = Open3.capture3(*limited(@status_limit), "status", "--json")
      state = status.success? ? JSON.parse(output) : {}
      case state["BackendState"]
      when "Running" then (state["Peer"] || {}).values
      when "NeedsLogin" then raise Error, Formats.error(:not_logged_in)
      when nil then raise Error, Formats.error(:tailscale_silent, reason: error.strip.lines.first&.strip)
      else raise Error, Formats.error(:tailscale_not_ready, reason: state["BackendState"])
      end
    end

    # The name on the Machines page is the first part of the DNS name.
    def find(peers, device)
      name = device.tailscale_name.downcase
      peers.find { |peer| peer["DNSName"].to_s.downcase.then { |dns| dns.split(".").first == name || dns.chomp(".") == name } }
    end

    # Reads until the copy ends. Returns the end of its output.
    def follow(copy, events, peer, name)
      text = +""
      news = "".b
      percent = nil
      moved_at = clock
      shown_at = -Float::INFINITY
      loop do
        ready = IO.select([copy, events].compact, nil, nil, 1)&.first.to_a
        text << copy.readpartial(4096).scrub("") if ready.include?(copy)
        if ready.include?(events)
          chunk = events.read_nonblock(65_536, exception: false)
          news << chunk if chunk.is_a?(String)
          events = nil unless chunk # it has ended
          now = sent(news, peer, name)
          if now && now != percent
            percent = now
            moved_at = clock
            if block_given? && clock - shown_at >= @interval
              shown_at = clock
              yield percent
            end
          end
        end
        next if clock - moved_at <= @stall_limit

        # Without any events we do not know whether it moves, so we ask the device.
        raise Error, Formats.error(:stopped_answering, percent: format("%.2f%%", percent || 0)) if percent || !answers?(peer, tries: 3)

        moved_at = clock
      end
    rescue EOFError # the copy has ended
      text
    end

    # Takes the complete events out of the text. Returns the last percentage in them, or nil.
    def sent(news, peer, name)
      percent = nil
      while (event = news.slice!(/\A.*?^}\n/m))
        files = JSON.parse(event[event.index("{")..].force_encoding("UTF-8"))["OutgoingFiles"].to_a
        # An older try with the same name can still be in the list. The newest is the last.
        file = files.reverse.find { |entry| entry["PeerID"] == peer["ID"] && URI.decode_uri_component(entry["Name"]).b == name.b }
        percent = file["Sent"] * 100.0 / file["DeclaredSize"] if file && !file["Finished"] && file["DeclaredSize"].to_i.positive?
      end
      percent
    rescue JSON::ParserError, ArgumentError
      nil
    end

    def reason(text)
      line = text.gsub(/\e\[[\d;]*[A-Za-z]/, "").split(/[\r\n]+/).map(&:strip).reject { |part| part.empty? || part.start_with?("#") }.last
      line || Formats.error(:no_reason)
    end

    def stop(command)
      Process.kill("KILL", command.pid)
    rescue Errno::ESRCH
      nil # already gone
    ensure
      command.close
    end

    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
