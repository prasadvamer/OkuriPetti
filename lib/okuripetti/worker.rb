require "securerandom"
require_relative "disk"
require_relative "formats"
require_relative "link"
require_relative "progress"
require_relative "storage"
require_relative "taildrop"
require_relative "telegram_download"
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

    # file: an IncomingFile, a Link or a Storage::Kept.
    # device: nil until the user chooses one.
    # path: where the file is, when it was downloaded before.
    # buttons: of the question for the device.
    # step: the text of what the job does now. view: its format and values.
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
      when :running then show(job, job.view[0], **job.view[1]) if job.view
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
      job&.status&.finish(Formats.text("cancelled"))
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
        raise Failed, Formats.text("failed", error: Formats.error(:not_kept)) if path.nil? && (job.path || job.file.is_a?(Storage::Kept))

        file = path ? job.file : check(job)
        path ||= fetch(file, job)
        keep(file, job) || deliver(path, file, job)
      end
    rescue Cancelled
      @logger.info("Cancelled")
      job.status.finish(Formats.text(path ? "cancelled_file_kept" : "cancelled"))
    rescue Failed => e
      @logger.error(e.message.lines.first.chomp)
      failed(job, source, path)
      job.status.finish(e.message)
    rescue StandardError => e
      @logger.error("#{e.class} in #{e.backtrace&.first}")
      failed(job, source, path)
      job.status.finish(Formats.text("failed", error: Formats.error(:unexpected)))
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
      values = { title: Disk.title(job.file), count: (ahead if ahead.positive?), s: ("s" if ahead > 1).to_s }
      write(job, job.device ? "waiting_for_device" : "new_file", device: job.device&.title, **values)
    end

    # Waits for a job and runs it. Also deletes old files, when no download runs.
    def turn(lane, wait: 60)
      thread = @lock.synchronize do
        lane.added.wait(@lock, wait) if lane.waiting.empty?
        job = lane.current = lane.waiting.shift
        job.step = Formats.text("checking", title: Disk.title(job.file), question: nil) if job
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
      job.status.finish(Formats.text("downloaded", title: Disk.title(file)), keep: :result)
      job
    end

    # Only here can a cancel stop the job.
    def stoppable(&) = Thread.handle_interrupt(Cancelled => :immediate, &)

    # key: of the format.
    def show(job, key, **values)
      job.view = [key, values]
      job.step = Formats.text(key, **values, question: nil)
      write(job, key, **values)
    end

    # Asks for the device as long as there is none.
    def write(job, key, **values)
      asks = job.device.nil?
      job.status.show(Formats.text(key, **values, question: (Formats.text("question") if asks)), buttons: (job.buttons if asks))
    end

    def check(job)
      show(job, "checking", title: Disk.title(job.file))
      return job.file unless job.file.is_a?(Link)

      file = stoppable { @web.check(job.file) }
      job.file = file # it has a name now
    rescue WebDownload::Error => e
      raise Failed, Formats.text("link_failed", error: e.message)
    end

    # Returns the path of the staged file.
    def fetch(file, job)
      progress = Progress.new(file.size)
      @disk.check(file.size) if file.size
      show(job, "downloading", file: Disk.name(file), **progress.values)
      path = stoppable do
        (file.is_a?(Link) ? @web : @download).call(file) do |bytes|
          progress.bytes = bytes
          show(job, "downloading", file: Disk.name(file), **progress.values)
        end
      end
      @logger.info("Staged in #{File.basename(File.dirname(path))}")
      path
    rescue Disk::NotEnoughSpace => e
      raise Failed, Formats.text(@storage.all.any? ? "no_space_delete_first" : "failed", error: e.message)
    rescue TelegramDownload::Error, WebDownload::Error => e
      raise Failed, Formats.text("download_failed", percent: (progress.percent if progress.started?), error: e.message)
    end

    def deliver(path, file, job)
      label = job.device.title
      progress = Progress.new(file.size || File.size(path))
      show(job, "sending", device: label, file: Disk.name(file), **progress.values)
      stoppable do
        @sending.synchronize do
          @taildrop.send_file(path, job.device) do |percent|
            progress.percent = percent
            show(job, "sending", device: label, file: Disk.name(file), **progress.values)
          end
        end
      end
      @storage.delivered(path, label)
      @logger.info("Delivered to #{job.device.id}")
      job.status.finish(Formats.text("delivered", device: label, title: Disk.title(file)), keep: :result)
    rescue Taildrop::Error => e
      raise Failed, Formats.text("not_delivered", error: e.message)
    end
  end
end
