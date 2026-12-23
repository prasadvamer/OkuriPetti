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
    # stalled: we gave up, nobody cancelled it.
    Claim = Struct.new(:request, :before, :part, :file, :stalled)

    # What the server has left of a download that nobody waits for. name: nil when we are not sure.
    # bytes: on the disk. time: of the last change.
    Unfinished = Data.define(:path, :name, :bytes, :time)
    NAMES = ".unfinished.json".freeze # in staging, so that a restart does not lose the names

    # tries: how often we continue a refused download without getting a single new byte.
    # idle: seconds without a change after which a part counts as unfinished. The server lets its
    # downloads take turns, so a pause of some minutes says nothing.
    def initialize(token:, api_url:, staging_dir:, logger:, interval: 3, read_timeout: READ_TIMEOUT,
                   stall_limit: STALL_LIMIT, tries: 5, pause: 10, idle: 600, server_dir: "/var/lib/telegram-bot-api")
      @uri = URI("#{api_url}/bot#{token}/getFile")
      @staging_dir = staging_dir
      @root = File.join(server_dir, token)
      @temp_dir = File.join(@root, "temp")
      @idle = idle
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
        claim = (take_back(file) if failures.zero?) || ask(file)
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

    # The largest first. Also the files that the server has completed after a restart of the bot.
    def unfinished = @lock.synchronize { find_unfinished }

    # Deletes those of the list that are still the same and still unused. Returns them, and those
    # that it had to keep. What is already gone is in neither.
    def delete_unfinished(list)
      @lock.synchronize do # so that no download can start meanwhile
        unused = find_unfinished
        delete, keep = list.select { |file| File.exist?(file.path) }.partition { |file| unused.include?(file) }
        delete.each { |file| FileUtils.rm_f(file.path) }
        [delete, keep]
      end
    end

    private

    def ask(file)
      @lock.synchronize do
        before = parts
        thread = Thread.new do
          path = nil
          path = try_get_file(file.id) || sleep(@interval) && nil until path
          path
        end
        thread.report_on_exception = false
        Claim.new(request: thread, before: before, file: file).tap { |claim| @claims << claim }
      end
    end

    # The server does not tell which files it uses. So all of its parts are left out while a
    # download has no known part, and always those that changed since a running one started.
    def find_unfinished
      now = parts
      assign(now)
      running = @claims.select { |claim| claim.request.alive? }
      free = running.all?(&:part) ? now.keys.select { |name| running.all? { |claim| claim.part != name && claim.before[name] == now[name] } } : []
      names = read_names
      paths = Dir.glob(File.join(@root, "*", "*")).reject { |path| File.dirname(path) == @temp_dir && !free.include?(File.basename(path)) }
      paths.filter_map { |path| leftover(path, names) }.sort_by { |file| [-file.bytes, file.path] }
    end

    def leftover(path, names)
      stat = File.lstat(path)
      time = [stat.mtime, stat.ctime].max
      return unless stat.file? && Time.now - time >= @idle

      bytes = stat.blocks * 512
      known = names[File.basename(path)] if File.dirname(path) == @temp_dir
      Unfinished.new(path: path, name: known, bytes: bytes, time: time)
    rescue Errno::ENOENT
      nil # just deleted
    end

    # The server cannot stop a download. So we let it end, and then delete the file.
    def abandon(file, claim)
      @lock.synchronize do
        claim.file = file
        @abandoned[file.key] = claim
      end
      Thread.new do
        downloaded(claim) until claim.request.join(@interval) # also writes down the name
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
        assign(now, claim)
        claim.part ? now[claim.part].last : 0
      end
    end

    # claim: stays in the list, also when its request has just ended.
    def assign(now, claim = nil)
      @claims.select! { |other| other.request.alive? || other.equal?(claim) }
      @claims.each { |other| other.part = nil unless now.key?(other.part) }
      searching = @claims.reject(&:part)
      return if searching.empty?

      fresh = now.keys.reject { |name| @claims.any? { |other| other.part == name || other.before.key?(name) } }
      searching.each do |other|
        other.part = now.except(*@claims.filter_map(&:part))
                        .reject { |name, state| other.before[name] == state }.max_by { |_name, (_time, bytes)| bytes }&.first
      end
      write_names(now, fresh, (searching.first if searching.one? && fresh.one? && searching.first.part == fresh.first))
    end

    # { name of the part => name of the file }
    def read_names
      names = JSON.parse(File.read(File.join(@staging_dir, NAMES)))
      names.is_a?(Hash) ? names : {}
    rescue SystemCallError, JSON::ParserError
      {}
    end

    # fresh: the new parts. The server can use the name of a deleted part again, so an old entry
    # says nothing about them. sure: the only claim that the only new part can belong to, or nil.
    def write_names(now, fresh, sure)
      return if fresh.empty?

      names = read_names.slice(*(now.keys - fresh))
      names[sure.part] = sure.file.name if sure
      path = File.join(@staging_dir, NAMES)
      FileUtils.mkdir_p(@staging_dir)
      File.write("#{path}.new", JSON.generate(names))
      File.rename("#{path}.new", path)
    rescue SystemCallError => e
      @logger.warn("Could not write down the name of a download (#{e.class})")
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
