require "securerandom"
require_relative "disk"
require_relative "link"
require_relative "progress"
require_relative "storage"
require_relative "taildrop"
require_relative "telegram_download"
require_relative "text"
require_relative "web_download"

module OkuriPetti
  # Runs the jobs one after the other.
  class Worker
    # Stops a running job from another thread. Not a StandardError, so that no download
    # takes it for a lost connection.
    class Cancelled < Exception; end # rubocop:disable Lint/InheritException
    class Failed < StandardError; end

    # file: an IncomingFile, a Link or a Storage::Kept.
    # path: where the file is, when it was downloaded before.
    Job = Data.define(:id, :file, :device, :status, :path) do
      def initialize(file:, device:, status:, id: SecureRandom.hex(4), path: nil) = super
    end

    def initialize(download:, web:, disk:, taildrop:, storage:, logger:)
      @download = download
      @web = web
      @disk = disk
      @taildrop = taildrop
      @storage = storage
      @logger = logger
      @lock = Mutex.new
      @added = ConditionVariable.new
      @waiting = []
    end

    def add(file, device, status, path: nil)
      job = Job.new(file: file, device: device, status: status, path: path)
      ahead = @lock.synchronize { @waiting.size + (@current ? 1 : 0) }
      waiting = "Waiting for #{ahead} other file#{'s' if ahead > 1}" if ahead.positive?
      status.show(Text.file("📥 For #{device.title}:", Disk.title(file), waiting))
      @lock.synchronize do
        @waiting << job
        @added.signal
      end
    end

    # [[job, step], ...], the running one first. The step of a waiting job is nil.
    def jobs = @lock.synchronize { [*(@current && [[@current, @step]]), *@waiting.map { |job| [job, nil] }] }

    # Stops a running or waiting job. Returns nil when there is no such job.
    # The job itself tells the user how it ended.
    def cancel(id)
      job = @lock.synchronize do
        if @current&.id == id
          @thread.raise(Cancelled) unless @cancelled
          @cancelled = true
          return @current
        end
        @waiting.find { |waiting| waiting.id == id }&.tap { |found| @waiting.delete(found) }
      end
      job&.status&.finish("🛑 Cancelled")
      job
    end

    # Adds the last failed job again. Returns nil when there is none.
    def retry_failed(status)
      job = @lock.synchronize { @failed.tap { @failed = nil } }
      job && add(job.file, job.device, status, path: job.path)
    end

    def start
      Thread.new do
        # The threads of the jobs inherit this. So a cancel can only arrive where a job allows it.
        Thread.handle_interrupt(Cancelled => :never) { loop { turn } }
      end
    end

    # One job. An error never names the file or the link, because it stays in the chat for a while.
    def run(job)
      path = nil
      Thread.handle_interrupt(Cancelled => :never) do
        path = job.path if job.path && File.exist?(job.path)
        raise Failed, "This file is not kept any more" if path.nil? && job.file.is_a?(Storage::Kept)

        file = path ? job.file : check(job)
        path ||= fetch(file, job)
        deliver(path, file, job)
      end
    rescue Cancelled
      @logger.info("Cancelled")
      job.status.finish("🛑 Cancelled#{"\n\nThe file is kept, see /files" if path}")
    rescue Failed => e
      @logger.error(e.message.lines.first.chomp)
      failed(job, path)
      job.status.finish("❌ #{e.message}")
    rescue StandardError => e
      @logger.error("#{e.class} in #{e.backtrace&.first}")
      failed(job, path)
      job.status.finish("❌ Failed: unexpected error, see the log")
    end

    private

    # Waits for a job and runs it. Also deletes old files, because now no download runs.
    def turn(wait: 60)
      thread = @lock.synchronize do
        @added.wait(@lock, wait) if @waiting.empty?
        job = @current = @waiting.shift
        @step = "🔎 Checking"
        @cancelled = false
        @thread = job && Thread.new { run(job) }
      end
      begin
        thread&.join
      rescue Cancelled
        nil # came when the job had already ended
      end
      @lock.synchronize { @current = nil }
      @storage.sweep(in_use: @lock.synchronize { @waiting.filter_map(&:path) })
    rescue StandardError => e
      @lock.synchronize { @current = nil }
      @logger.error("#{e.class} in #{e.backtrace&.first}")
    end

    def failed(job, path)
      return if path.nil? && job.file.is_a?(Storage::Kept) # nothing left to try

      @lock.synchronize { @failed = job.with(path: path) }
    end

    # Only here can a cancel stop the job.
    def stoppable(&) = Thread.handle_interrupt(Cancelled => :immediate, &)

    def show(job, step, file, progress = nil)
      @step = "#{step}#{progress&.percent}"
      job.status.show(Text.file("#{@step}:", progress ? file.name : Disk.title(file), progress&.details))
    end

    def check(job)
      show(job, "🔎 Checking", job.file)
      return job.file unless job.file.is_a?(Link)

      file = stoppable { @web.check(job.file) }
      @lock.synchronize { @current = @current.with(file: file) if @current&.id == job.id } # it has a name now
      file
    rescue WebDownload::Error => e
      raise Failed, "Link failed: #{e.message}"
    end

    # Returns the path of the staged file.
    def fetch(file, job)
      progress = Progress.new(file.size)
      @disk.check(file.size) if file.size
      show(job, "⬇️ Downloading", file)
      path = stoppable do
        (file.is_a?(Link) ? @web : @download).call(file) do |bytes|
          progress.bytes = bytes
          show(job, "⬇️ Downloading", file, progress)
        end
      end
      @logger.info("Staged in #{File.basename(File.dirname(path))}")
      path
    rescue Disk::NotEnoughSpace => e
      raise Failed, "#{e.message}#{"\n\nDelete a kept file with /files, then send /retry" if @storage.all.any?}"
    rescue TelegramDownload::Error, WebDownload::Error => e
      raise Failed, "Download failed#{" at#{progress.percent}" unless progress.percent.empty?}: #{e.message}"
    end

    def deliver(path, file, job)
      label = job.device.title
      progress = Progress.new(file.size || File.size(path))
      show(job, "📤 Sending to #{label}", file)
      stoppable do
        @taildrop.send_file(path, job.device) do |percent|
          progress.percent = percent
          show(job, "📤 Sending to #{label}", file, progress)
        end
      end
      @storage.delivered(path)
      @logger.info("Delivered to #{job.device.id}")
      job.status.finish(Text.file("✅ Delivered to #{label}:", Disk.title(file)), keep: :result)
    rescue Taildrop::Error => e
      raise Failed, "Not delivered: #{e.message}\n\nThe file is kept. /retry sends it again."
    end
  end
end
