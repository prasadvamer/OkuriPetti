require "fileutils"
require "json"
require "net/http"
require "securerandom"
require_relative "formats"
require_relative "incoming_file"

module OkuriPetti
  # Downloads a Telegram file with the local Bot API server and moves it to staging.
  #
  # getFile answers only when the whole file is on disk. Until then we look at the
  # server's temp folder to see the progress.
  class TelegramDownload
    class Error < StandardError; end
    # The server answered with an error.
    class Refused < Error; end

    # The server closes a quiet connection after some minutes, but goes on downloading.
    # So we ask again, and give up only when no new bytes arrive for STALL_LIMIT.
    READ_TIMEOUT = 240
    STALL_LIMIT = 600

    # A download on the server. request: the thread that asks for it.
    # before: the parts that were there when it started. part: the name of its own one.
    # file: only when it is abandoned. stalled: we gave up, nobody cancelled it.
    Claim = Struct.new(:request, :before, :part, :file, :stalled)

    # tries: how often we continue a refused download without getting a single new byte.
    def initialize(token:, api_url:, staging_dir:, logger:, interval: 3, read_timeout: READ_TIMEOUT,
                   stall_limit: STALL_LIMIT, tries: 5, pause: 10, server_dir: "/var/lib/telegram-bot-api")
      @uri = URI("#{api_url}/bot#{token}/getFile")
      @staging_dir = staging_dir
      @temp_dir = File.join(server_dir, token, "temp")
      @logger = logger
      @interval = interval
      @read_timeout = read_timeout
      @stall_limit = stall_limit
      @tries = tries
      @pause = pause
      @lock = Mutex.new
      @claims = [] # the running ones, also the abandoned, in the order in which they started
      @abandoned = {} # key of the file => its claim
    end

    # Returns the path of the staged file. Calls the block with the downloaded bytes.
    def call(file)
      failures = 0
      begin
        moved_at = clock
        bytes = 0
        claim = (take_back(file) if failures.zero?) || ask(file.id)
        until claim.request.join(@interval)
          now = downloaded(claim)
          if now.positive? && now != bytes # less than before when the claim had the wrong part
            bytes = now
            moved_at = clock
            yield bytes if block_given?
          elsif clock - moved_at > @stall_limit
            claim.stalled = true
            raise Error, Formats.error(:no_new_data, minutes: @stall_limit / 60)
          end
        end
      rescue Refused => e
        # Telegram can refuse a file in the middle of a download ("temporarily unavailable").
        # The server keeps the part that it has. Without any data the file itself is the problem.
        bytes = [bytes, downloaded(claim)].max
        raise if bytes.zero? && failures.zero?

        failures = bytes.positive? ? 1 : failures + 1
        raise if failures >= @tries

        @logger.warn("getFile: #{e.message}. Trying again after #{bytes} bytes")
        sleep(@pause)
        retry
      end
      stage(claim.request.value, file)
    ensure
      abandon(file, claim) if claim&.request&.alive?
    end

    # The files that somebody cancelled and that the server still downloads.
    def cancelled = @lock.synchronize { @abandoned.values.reject(&:stalled).map(&:file) }

    # The bytes that the server will still write for downloads that nobody waits for.
    # wanted: does not count, because the download of this file goes on for its new job.
    def missing(wanted = nil)
      claims = @lock.synchronize { @abandoned.values }.reject { |claim| wanted.is_a?(IncomingFile) && claim.file.key == wanted.key }
      claims.sum { |claim| [claim.file.size.to_i - downloaded(claim), 0].max }
    end

    private

    def ask(file_id)
      before = parts
      thread = Thread.new do
        path = nil
        path = try_get_file(file_id) || sleep(@interval) && nil until path
        path
      end
      thread.report_on_exception = false
      Claim.new(thread, before).tap { |claim| @lock.synchronize { @claims << claim } }
    end

    # The server cannot stop a download. So we let it end, and then delete the file.
    def abandon(file, claim)
      @lock.synchronize do
        claim.file = file
        @abandoned[file.key] = claim
      end
      Thread.new do
        path = claim.request.value
        mine = @lock.synchronize { @abandoned.delete(file.key) if @abandoned[file.key].equal?(claim) }
        File.delete(path) if mine
      rescue StandardError # there is no file
        @lock.synchronize { @abandoned.delete(file.key) if @abandoned[file.key].equal?(claim) }
      end
    end

    # When the user sends the same file again, we go on with the download that still runs.
    def take_back(file) = @lock.synchronize { @abandoned.delete(file.key)&.tap { |claim| claim.stalled = nil } }

    # Returns the path, or nil when we should ask again.
    def try_get_file(file_id)
      http = Net::HTTP.new(@uri.host, @uri.port)
      http.read_timeout = @read_timeout
      http.max_retries = 0
      response = http.start { |open| open.post(@uri.path, JSON.generate(file_id: file_id), "Content-Type" => "application/json") }
      answer = JSON.parse(response.body)
      return answer.dig("result", "file_path") || raise(Error, Formats.error(:no_file_path)) if answer["ok"]

      code = answer["error_code"].to_i
      raise Refused, answer["description"].to_s unless code == 429 || code >= 500

      @logger.warn("getFile: error #{code}, asking again")
      nil
    rescue Timeout::Error, SystemCallError, SocketError, IOError, JSON::ParserError => e
      @logger.debug("getFile: #{e.class}, asking again")
      nil
    end

    # The parts of a file arrive in any order, so its length says nothing. We count the
    # blocks that are really on disk.
    #
    # The names say nothing about the file. So a new part belongs to the oldest download that has
    # none yet. When two start at the same moment, that can be wrong. It ends as soon as the part
    # of the smaller file is complete and goes away.
    def downloaded(claim)
      @lock.synchronize do
        now = parts
        @claims.select! { |other| other.request.alive? || other.equal?(claim) }
        @claims.each do |other|
          other.part = nil unless now.key?(other.part)
          other.part ||= now.except(*@claims.filter_map(&:part))
                            .reject { |name, state| other.before[name] == state }.max_by { |_name, (_time, bytes)| bytes }&.first
        end
        claim.part ? now[claim.part].last : 0
      end
    end

    # { name => [time of the last change, bytes] }
    def parts
      Dir.children(@temp_dir).each_with_object({}) do |name, found|
        stat = File.stat(File.join(@temp_dir, name))
        found[name] = [stat.mtime, stat.blocks * 512] if stat.file?
      rescue Errno::ENOENT
        nil # just finished
      end
    rescue Errno::ENOENT
      {}
    end

    def stage(path, file)
      raise Error, Formats.error(:not_local) unless path.start_with?("/")

      size = File.size(path)
      raise Error, Formats.error(:wrong_size, done: size, total: file.size) if file.size && size != file.size

      folder = File.join(@staging_dir, SecureRandom.hex(4))
      FileUtils.mkdir_p(folder)
      target = File.join(folder, file.name)
      File.rename(path, target)
      target
    rescue SystemCallError => e
      # The message contains the path, and the path contains the bot token.
      raise Error, Formats.error(:cannot_move, reason: e.class.name.split("::").last)
    end

    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
