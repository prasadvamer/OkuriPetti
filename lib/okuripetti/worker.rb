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
  # Downloads the files in the order in which they came, also while nobody has chosen a device
  # yet. A file whose device is known is sent before the next download starts. Files that are
  # already here do not wait for a download.
  class Worker
    # Stops a running job from another thread. Not a StandardError, so that no download
    # takes it for a lost connection.
    class Cancelled < Exception; end # rubocop:disable Lint/InheritException
    class Failed < StandardError; end

    QUESTION = "Where should it go?".freeze

    # file: an IncomingFile, a Link or a Storage::Kept.
    # device: nil until the user chooses one.
    # path: where the file is, when it was downloaded before.
    # buttons: of the question for the device.
    # step: what the job does now, with the name of the file. view: the same, not yet as text.
    # Only for a running job.
    Job = Struct.new(:id, :file, :device, :status, :path, :buttons, :step, :view, :cancelled, keyword_init: true) do
      def initialize(id: SecureRandom.hex(4), **) = super
    end

    # A queue whose jobs run one after the other.
    Lane = Struct.new(:waiting, :added, :current, :thread)

    def initialize(download:, web:, disk:, taildrop:, storage:, logger:)
      @download = download
      @web = web
      @disk = disk
      @taildrop = taildrop
      @storage = storage
      @logger = logger
      @lock = Mutex.new
      @sending = Mutex.new # one delivery at a time
      @downloads = Lane.new([], ConditionVariable.new) # also sends what it downloaded
      @deliveries = Lane.new([], ConditionVariable.new) # files that are already here
      @kept = [] # messages whose file was downloaded without a device
    end

    def add(file, device, status, path: nil, buttons: nil)
      path = nil unless path && File.exist?(path)
      enqueue(Job.new(file: file, device: device, status: status, path: path, buttons: buttons))
    end

    # [[job, step], ...], the running ones first. The step of a waiting job is nil.
    def jobs
      @lock.synchronize do
        lanes.filter_map(&:current).map { |job| [job, job.step] } + lanes.flat_map(&:waiting).map { |job| [job, nil] }
      end
    end

    # Returns the job that asks for its device in this message, or nil.
    def asking(message_id)
      @lock.synchronize do
        [*lanes.filter_map(&:current), *lanes.flat_map(&:waiting)]
          .find { |job| job.device.nil? && job.status.message_id == message_id }
      end
    end

    # True when the file of this question was downloaded before anybody chose a device.
    def kept?(message_id) = @lock.synchronize { @kept.include?(message_id) }

    # Sets the device of a job that has none. Returns nil when the job has ended.
    def choose(job, device)
      place = @lock.synchronize do
        next if job.device

        place = if @downloads.waiting.include?(job) then :waiting
                elsif @downloads.current.equal?(job) && !@kept.include?(job.status.message_id) then :running
                end
        job.device = device if place
        place
      end
      # The new text also takes the buttons away.
      case place
      when :waiting then announce(job, @downloads) # keeps its place in the queue
      when :running then show(job, *job.view) if job.view
      end
      place && job
    end

    # Stops a running or waiting job. Returns nil when there is no such job.
    # The job itself tells the user how it ended.
    def cancel(id)
      job = @lock.synchronize do
        if (lane = lanes.find { |found| found.current&.id == id })
          lane.thread.raise(Cancelled) unless lane.current.cancelled
          lane.current.cancelled = true
          return lane.current
        end
        found = lanes.flat_map(&:waiting).find { |waiting| waiting.id == id }
        lanes.each { |other| other.waiting.delete(found) } if found
        found
      end
      job&.status&.finish("🛑 Cancelled")
      job
    end

    # Adds the last failed job again. Returns nil when there is none.
    def retry_failed(status)
      job = @lock.synchronize { @failed.tap { @failed = nil } }
      job && add(job.file, job.device, status, path: job.path, buttons: job.buttons)
    end

    def start
      lanes.map do |lane|
        Thread.new do
          # The threads of the jobs inherit this. So a cancel can only arrive where a job allows it.
          Thread.handle_interrupt(Cancelled => :never) { loop { turn(lane) } }
        end
      end
    end

    # One job. An error never names the file or the link, because it stays in the chat for a while.
    def run(job)
      path = nil
      source = job.file # for another try: the check can change a link
      Thread.handle_interrupt(Cancelled => :never) do
        path = job.path if job.path && File.exist?(job.path)
        # Only the other queue may download.
        raise Failed, "This file is not kept any more" if path.nil? && (job.path || job.file.is_a?(Storage::Kept))

        file = path ? job.file : check(job)
        path ||= fetch(file, job)
        keep(file, job) || deliver(path, file, job)
      end
    rescue Cancelled
      @logger.info("Cancelled")
      job.status.finish("🛑 Cancelled#{"\n\nThe file is kept, see /files" if path}")
    rescue Failed => e
      @logger.error(e.message.lines.first.chomp)
      failed(job, source, path)
      job.status.finish("❌ #{e.message}")
    rescue StandardError => e
      @logger.error("#{e.class} in #{e.backtrace&.first}")
      failed(job, source, path)
      job.status.finish("❌ Failed: unexpected error, see the log")
    end

    private

    def lanes = [@downloads, @deliveries]

    def enqueue(job)
      lane = job.path ? @deliveries : @downloads
      announce(job, lane)
      @lock.synchronize do
        lane.waiting << job
        lane.added.signal
      end
      job
    end

    # Shows a waiting job, and how many are before it.
    def announce(job, lane)
      ahead = @lock.synchronize { (lane.waiting.index(job) || lane.waiting.size) + (lane.current ? 1 : 0) }
      waiting = "Waiting for #{ahead} other file#{'s' if ahead > 1}" if ahead.positive?
      write(job, job.device ? "📥 For #{job.device.title}:" : "📥 New file:", Disk.title(job.file), waiting)
    end

    # Waits for a job and runs it. Also deletes old files, when no download runs.
    def turn(lane, wait: 60)
      thread = @lock.synchronize do
        lane.added.wait(@lock, wait) if lane.waiting.empty?
        job = lane.current = lane.waiting.shift
        job.step = Text.file("🔎 Checking:", Disk.title(job.file)) if job
        lane.thread = job && Thread.new { run(job) }
      end
      begin
        thread&.join
      rescue Cancelled
        nil # came when the job had already ended
      end
      @lock.synchronize { lane.current = nil }
      @storage.sweep(in_use: paths) if lane.equal?(@downloads)
    rescue StandardError => e
      @lock.synchronize { lane.current = nil }
      @logger.error("#{e.class} in #{e.backtrace&.first}")
    end

    # The files that a job still needs.
    def paths = @lock.synchronize { [@deliveries.current, *@deliveries.waiting].compact.filter_map(&:path) }

    def failed(job, source, path)
      return if path.nil? && source.is_a?(Storage::Kept) # nothing left to try

      @lock.synchronize { @failed = Job.new(file: source, device: job.device, path: path, buttons: job.buttons) }
    end

    # Ends a job without a device. The file stays in /files. Returns nil when the device is known.
    def keep(file, job)
      @lock.synchronize do
        return if job.device

        @kept << job.status.message_id
      end
      job.status.finish(Text.file("✅ Downloaded:", Disk.title(file), "Send it with /files"), keep: :result)
      job
    end

    # Only here can a cancel stop the job.
    def stoppable(&) = Thread.handle_interrupt(Cancelled => :immediate, &)

    def show(job, step, file, progress = nil)
      job.view = [step, file, progress]
      head = ["#{step}#{progress&.percent}:", progress&.details].compact.join(" ")
      name = progress ? file.name : Disk.title(file) # the progress already has the size
      job.step = Text.file(head, name)
      write(job, head, name)
    end

    # Asks for the device as long as there is none.
    def write(job, head, name, note = nil)
      device = job.device
      note = [note, (QUESTION unless device)].compact.join("\n")
      job.status.show(Text.file(head, name, (note unless note.empty?)), buttons: (job.buttons unless device))
    end

    def check(job)
      show(job, "🔎 Checking", job.file)
      return job.file unless job.file.is_a?(Link)

      file = stoppable { @web.check(job.file) }
      job.file = file # it has a name now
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
        @sending.synchronize do
          @taildrop.send_file(path, job.device) do |percent|
            progress.percent = percent
            show(job, "📤 Sending to #{label}", file, progress)
          end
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
