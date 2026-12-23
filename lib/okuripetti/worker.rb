require "securerandom"
require_relative "disk"
require_relative "formats"
require_relative "incoming_file"
require_relative "keyboard"
require_relative "link"
require_relative "progress"
require_relative "storage"
require_relative "taildrop"
require_relative "telegram_download"
require_relative "web_download"

module OkuriPetti
  # Runs up to LIMIT jobs at the same time. Files for the same device go one after the other, in
  # the order in which they came. As long as nobody has chosen a device, a file waits only for
  # the other files of its sender without a device. Files that are already here do not wait
  # for a download.
  class Worker
    # Stops a running job from another thread. Not a StandardError, so that no download
    # takes it for a lost connection.
    class Cancelled < Exception; end # rubocop:disable Lint/InheritException
    class Failed < StandardError; end

    # file: an IncomingFile, a Link or a Storage::Kept.
    # device: nil until the user chooses one.
    # path: where the file is, when it was downloaded before.
    # buttons: of the question for the device.
    # step: returns the text of what the job does now, for the queue.
    # delivery: :waits when the file is here but the device still gets another one, :sends, or nil.
    # talk: held while the question is shown or removed. answered: it is removed, for good.
    # thread: runs the job. These and cancelled are only for a running job.
    # cancelled_by: the name of the owner of the device, when it was not the sender who cancelled.
    Job = Struct.new(:id, :file, :device, :status, :path, :buttons, :step, :delivery, :talk, :answered, :thread, :cancelled, :cancelled_by, keyword_init: true) do
      def initialize(id: SecureRandom.hex(4), talk: Mutex.new, **) = super

      # The chat with the bot has the same id as its user.
      def sender = status.chat_id

      # user: a Telegram user id.
      def cancellable_by?(user) = !user.nil? && [sender, device&.owner_id].include?(user)

      # Must these two run one after the other? The server has only one copy of a Telegram file,
      # so two downloads of the same file would take it away from each other.
      def blocks?(other)
        return true if device ? device.address == other.device&.address : other.device.nil? && sender == other.sender

        path.nil? && file.is_a?(IncomingFile) && other.file.is_a?(IncomingFile) && file.key == other.file.key
      end
    end

    LIMIT = 3 # more at the same time would make all of them slow

    # Both are lists of jobs, in the order in which they came.
    Lane = Struct.new(:waiting, :running) do
      # The waiting jobs that no other job blocks.
      def ready(jobs = waiting)
        jobs.each_with_index.reject { |job, index| [*running, *jobs.first(index)].any? { |other| other.blocks?(job) } }.map(&:first)
      end

      # How many files must end before this one can start.
      def ahead(job)
        earlier = waiting.take_while { |other| !other.equal?(job) }
        [(running + earlier).count { |other| other.blocks?(job) }, running.size + ready(earlier).size - LIMIT + 1, 0].max
      end

      # What a waiting job waits for: the last job before it that blocks it, or :any when
      # nothing blocks it but the limit is reached.
      def reason(job)
        earlier = waiting.take_while { |other| !other.equal?(job) }
        (running + earlier).reverse.find { |other| other.blocks?(job) } || (:any if running.size >= LIMIT)
      end
    end

    def initialize(download:, web:, disk:, taildrop:, storage:, logger:)
      @download = download
      @web = web
      @disk = disk
      @taildrop = taildrop
      @storage = storage
      @logger = logger
      @lock = Mutex.new
      @sending = {} # address of a device => Mutex, because it gets one file at a time
      @downloads = Lane.new([], []) # also sends what it downloaded
      @deliveries = Lane.new([], []) # files that are already here
      @kept = [] # messages whose file was downloaded without a device
      @failed = {} # sender => the last job that failed
    end

    def add(file, device, status, path: nil, buttons: nil)
      path = nil unless path && File.exist?(path)
      enqueue(Job.new(file: file, device: device, status: status, path: path, buttons: buttons))
    end

    # [[job, step, reason], ...], the running ones first. The step of a waiting job is nil. The
    # reason tells what a job waits for, see Lane, or is nil. A cancelled job can still need a moment to end,
    # but it is not in the list any more.
    def jobs
      @lock.synchronize do
        running = lanes.flat_map(&:running)
        running.reject(&:cancelled).map { |job| [job, job.step.call, (sent_before(job, running) if job.delivery == :waits)] } +
          lanes.flat_map { |lane| lane.waiting.map { |job| [job, nil, lane.reason(job)] } }
      end
    end

    # The files that were cancelled and that the Telegram server still downloads.
    def background = @download.cancelled

    # What the Telegram server has left of downloads that nobody waits for, see TelegramDownload.
    def unfinished = @download.unfinished
    def delete_unfinished(list) = @download.delete_unfinished(list)

    # Returns the job that asks for its device in this message, or nil.
    def asking(message_id)
      @lock.synchronize do
        lanes.flat_map { |lane| lane.running + lane.waiting }
          .find { |job| job.device.nil? && job.status.message_id == message_id }
      end
    end

    # True when the file of this question was downloaded before anybody chose a device.
    def kept?(message_id) = @lock.synchronize { @kept.include?(message_id) }

    # Sets the device of a job that has none. Returns nil when the job has ended.
    def choose(job, device)
      chosen = @lock.synchronize do
        next if job.device

        waits = @downloads.waiting.include?(job)
        runs = @downloads.running.include?(job) && !@kept.include?(job.status.message_id)
        job.device = device if waits || runs
      end
      remove_question(job) if chosen
      dispatch # the device decides what a job waits for
      chosen && job
    end

    # Stops a running or waiting job. Returns nil when there is no such job, and :refused when
    # this user may not do it. by: a Telegram user id.
    # The job itself tells the user how it ended.
    def cancel(id, by:)
      job = @lock.synchronize do
        any = lanes.flat_map { |lane| lane.running + lane.waiting }.find { |found| found.id == id }
        return :refused unless any.nil? || any.cancellable_by?(by)

        any.cancelled_by = any.device.owner if any && !any.cancelled && by != any.sender
        if (running = lanes.flat_map(&:running).find { |found| found.id == id })
          running.thread.raise(Cancelled) unless running.cancelled
          running.cancelled = true
          return running
        end
        found = lanes.flat_map(&:waiting).find { |waiting| waiting.id == id }
        lanes.each { |other| other.waiting.delete(found) } if found
        found
      end
      dispatch
      finish(job, cancelled_text(job)) if job
      job
    end

    # Adds the last failed job of this chat again. Returns nil when there is none.
    def retry_failed(status)
      job = @lock.synchronize { @failed.delete(status.chat_id) }
      job && add(job.file, job.device, status, path: job.path, buttons: job.buttons)
    end

    # Returns the threads.
    def start
      @started = true
      dispatch
      [Thread.new { loop { sleep(60) && sweep } }]
    end

    # One job.
    def run(job)
      path = nil
      source = job.file # for another try: the check can change a link
      Thread.handle_interrupt(Cancelled => :never) do
        path = job.path if job.path && File.exist?(job.path)
        # Only the other lane may download.
        raise failure("failed", job.file, Formats.error(:not_kept)) if path.nil? && (job.path || job.file.is_a?(Storage::Kept))

        file = path ? job.file : check(job)
        path ||= fetch(file, job)
        keep(file, job) || deliver(path, file, job)
      end
    rescue Cancelled
      @logger.info("Cancelled")
      finish(job, cancelled_text(job, kept: path))
    rescue Failed => e
      @logger.error(e.message.lines.first.chomp)
      failed(job, source, path)
      finish(job, e.message)
    rescue StandardError => e
      @logger.error("#{e.class} in #{e.backtrace&.first}")
      failed(job, source, path)
      finish(job, failure("failed", job.file, Formats.error(:unexpected)).message)
    end

    private

    def lanes = [@downloads, @deliveries]

    # The job whose file the device of this one gets now.
    def sent_before(job, running) = running.find { |other| other.delivery == :sends && other.device.address == job.device.address }

    def cancelled_text(job, kept: false)
      key = if kept then "cancelled_file_kept"
            elsif background.include?(job.file) then "cancelled_goes_on"
            else "cancelled"
            end
      Formats.text("ended.#{key}", owner: job.cancelled_by, title: Disk.title(job.file))
    end

    # The error to raise. key: below "ended" in the formats. The first line goes into the log, so the name of the
    # file is not in it.
    def failure(key, file, error, **values) = Failed.new(Formats.text("ended.#{key}", title: file && Disk.title(file), error: error, **values))

    def enqueue(job)
      lane = job.path ? @deliveries : @downloads
      job.device ? remove_question(job) : announce(job, lane)
      @lock.synchronize { lane.waiting << job }
      dispatch
      job
    end

    # Asks for the device of a waiting job, and shows how many are before it.
    def announce(job, lane)
      ahead = @lock.synchronize { lane.ahead(job) }
      ask(job, "steps.new_file", title: Disk.title(job.file), count: (ahead if ahead.positive?), s: ("s" if ahead > 1).to_s)
    end

    # Starts every job that has nothing to wait for.
    def dispatch
      @lock.synchronize do
        next unless @started

        lanes.each do |lane|
          lane.ready.first([LIMIT - lane.running.size, 0].max).each do |job|
            lane.waiting.delete_if { |waiting| waiting.equal?(job) }
            lane.running << job
            job.step = step("steps.checking", title: Disk.title(job.file))
            # The thread inherits this. So a cancel can only arrive where the job allows it.
            job.thread = Thread.handle_interrupt(Cancelled => :never) { Thread.new { turn(job, lane) } }
          end
        end
      end
    end

    def turn(job, lane)
      begin
        run(job)
      rescue Cancelled
        nil # came when the job had already ended
      rescue StandardError => e
        @logger.error("#{e.class} in #{e.backtrace&.first}")
      end
      # Not in an ensure: when the bot stops, no other job may start.
      @lock.synchronize { lane.running.delete_if { |running| running.equal?(job) } }
      sweep if lane.equal?(@downloads)
      dispatch
    end

    # Deletes old files, when no download runs. No job can start meanwhile.
    def sweep
      @lock.synchronize do
        next if @downloads.running.any?

        # The files that a job still needs.
        @storage.sweep(in_use: (@deliveries.running + @deliveries.waiting).filter_map(&:path))
      end
    rescue StandardError => e
      @logger.error("#{e.class} in #{e.backtrace&.first}")
    end

    def sending(device) = @lock.synchronize { @sending[device.address] ||= Mutex.new }

    def failed(job, source, path)
      return if path.nil? && source.is_a?(Storage::Kept) # nothing left to try

      @lock.synchronize { @failed[job.sender] = Job.new(file: source, device: job.device, path: path, buttons: job.buttons) }
    end

    # Ends a job without a device. The file stays in /files. Returns nil when the device is known.
    def keep(file, job)
      @lock.synchronize do
        return if job.device

        @kept << job.status.message_id
      end
      job.status.finish(Formats.text("steps.downloaded", title: Disk.title(file)), keep: :result)
      job
    end

    # Only here can a cancel stop the job.
    def stoppable(&) = Thread.handle_interrupt(Cancelled => :immediate, &)

    # key: of the format. progress: of a transfer. The queue asks it again each time, so that the
    # time that is left goes on.
    def show(job, key, progress = nil, **values)
      job.step = step(key, progress, **values)
      ask(job, key, **values, **progress&.values.to_h)
    end

    def step(key, progress = nil, **values) = -> { Formats.text(key, **values, **progress&.values.to_h, question: nil) }

    # Asks for the device as long as there is none. After that, only the queue shows the job.
    def ask(job, key, **values)
      job.talk.synchronize do
        next if job.device

        text = Formats.text(key, **values, question: Formats.text("question"))
        job.status.show(Keyboard.widen(text, job.buttons), buttons: job.buttons)
      end
    end

    # Only once, because later the message is the one that tells how the job ended.
    def remove_question(job)
      job.talk.synchronize do
        next if job.answered

        job.answered = true
        job.status.start_over
      end
    end

    # Tells how the job ended: in place of the question, or in a new message when there is a device.
    def finish(job, text, **options)
      remove_question(job) if job.device
      job.status.finish(text, **options)
    end

    def check(job)
      show(job, "steps.checking", title: Disk.title(job.file))
      return job.file unless job.file.is_a?(Link)

      file = stoppable { @web.check(job.file) }
      job.file = file # it has a name now
    rescue WebDownload::Error => e
      raise failure("link_failed", (job.file if job.file.named?), e.message)
    end

    # Returns the path of the staged file.
    def fetch(file, job)
      progress = Progress.new(file.size)
      # The device can be chosen meanwhile.
      shows = -> { show(job, "steps.downloading", progress, device: job.device&.title, file: Disk.name(file)) }
      path = @disk.reserve(file.size, file: file) do |space|
        shows.call
        stoppable do
          (file.is_a?(Link) ? @web : @download).call(file) do |bytes|
            progress.bytes = space.used = bytes
            shows.call
          end
        end
      end
      @logger.info("Staged in #{File.basename(File.dirname(path))}")
      path
    rescue Disk::NotEnoughSpace => e
      raise failure(@storage.all.any? ? "no_space_delete_first" : "failed", file, e.message)
    rescue TelegramDownload::Error, WebDownload::Error => e
      raise failure("download_failed", file, e.message, percent: (progress.percent if progress.started?))
    end

    def deliver(path, file, job)
      label = job.device.title
      progress = Progress.new(file.size || File.size(path))
      sends = -> { show(job, "steps.sending", progress, device: label, file: Disk.name(file)) }
      lock = sending(job.device)
      if lock.locked?
        job.delivery = :waits
        show(job, "steps.waiting_to_send", device: label, title: Disk.title(file))
      end
      stoppable do
        lock.synchronize do
          job.delivery = :sends
          sends.call
          @taildrop.send_file(path, job.device) do |percent|
            progress.percent = percent
            sends.call
          end
        end
      end
      job.delivery = nil # the next one has the device now
      @storage.delivered(path, label)
      @logger.info("Delivered to #{job.device.id}")
      finish(job, Formats.text("delivered", device: label, title: Disk.title(file)), keep: :result)
    rescue Taildrop::Error => e
      raise failure("not_delivered", file, e.message)
    end
  end
end
