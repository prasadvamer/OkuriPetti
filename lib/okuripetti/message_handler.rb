require_relative "devices"
require_relative "disk"
require_relative "formats"
require_relative "incoming_file"
require_relative "keyboard"
require_relative "link"
require_relative "status_message"
require_relative "storage"
require_relative "taildrop"
require_relative "web_download"
require_relative "worker"

module OkuriPetti
  # Decides what to do with each Telegram message and each pressed button.
  class MessageHandler
    UPDATES = %w[message callback_query].freeze
    COMMANDS = %w[files status devices retry].freeze # for /start and for the menu
    LIST_LIMIT = 15
    BLOCK_LIMIT = 5 # in the blocks below the lists
    TEXT_LIMIT = 4096 # of Telegram. With long names, less than LIST_LIMIT can fit.
    INDENT = ("\u2003" * 2).freeze # wide spaces, which Telegram does not remove
    CANCEL = "cancel".freeze
    DEVICE = "to:".freeze
    MENU = /\A(file|send|drop|clean|wipe|back|ask|stop|close|#{Keyboard::OWNER})\b/

    # web: checks a link before it gets into the queue.
    # background: runs a block in another thread. The tests run it at once.
    # refresh: seconds between two updates of the message with the queue.
    def initialize(api:, worker:, web:, devices:, taildrop:, storage:, disk:, settings:, allowed_ids:, logger:,
                   background: ->(&work) { Thread.new(&work) }, refresh: 3)
      @api = api
      @worker = worker
      @web = web
      @background = background
      @refresh = refresh
      @devices = devices
      @taildrop = taildrop
      @storage = storage
      @disk = disk
      @settings = settings
      @allowed_ids = allowed_ids
      @logger = logger
      @answered = {} # questions that already got their tap
      @menus = {} # open lists with buttons, by the id of their message
      @cleaning = {} # the unfinished downloads that a question is about, by the id of its message
      @queues = {} # chat => the id of its message with the queue
      @menu_lock = Mutex.new # so that an update of the queue cannot replace what came after a tap
    end

    # The menu button next to the text field of Telegram.
    def set_menu
      @api.set_my_commands(commands: ["start", *COMMANDS].map do |name|
        { command: name, description: "#{Formats.text("commands.#{name}.icon")} #{Formats.text("commands.#{name}.text").capitalize}" }
      end)
    rescue Telegram::Bot::Exceptions::ResponseError, Faraday::Error => e
      @logger.warn("Could not set the command menu (#{e.class})")
    end

    def handle(update)
      return unless update.respond_to?(:from) && update.from
      return @logger.info("Ignored a message from user #{update.from.id}") unless @allowed_ids.include?(update.from.id)

      guarded(update) do
        case update
        when Telegram::Bot::Types::Message then message(update) if update.chat.type == "private"
        when Telegram::Bot::Types::CallbackQuery then button(update)
        end
      end
    end

    private

    # An error with one message must not stop the bot, which would lose the queue of everybody.
    def guarded(update)
      yield
    rescue Telegram::Bot::Exceptions::ResponseError, Faraday::Error => e
      @logger.error("Could not answer (#{e.class})")
    rescue StandardError => e
      log_unexpected(e)
      tell_unexpected(update)
    end

    # Without the text of the error, which could contain the bot token.
    def log_unexpected(error) = @logger.error("#{error.class} in #{error.backtrace&.first}")

    # The user's message stays, so that a file does not have to be found again.
    def tell_unexpected(update)
      text = Formats.error(:unexpected)
      return answer(update, text) if update.is_a?(Telegram::Bot::Types::CallbackQuery)

      own_status(update).finish(Formats.text("failed", error: text))
    rescue StandardError => e
      log_unexpected(e)
    end

    def message(message)
      if (file = IncomingFile.from_message(message))
        ask(status_for(message), file)
      elsif (link = Link.from_message(message))
        # A slow server must not stop the bot from answering other messages.
        @background.call { check(status_for(message), link) }
      else
        command(message)
      end
    rescue Devices::Error => e
      status_for(message).finish(Formats.text("failed", error: e.message))
    end

    def command(message)
      case message.text.to_s[%r{\A/(\w+)}, 1]
      when "devices" then devices(message)
      when "files" then files(message)
      when "status" then status(message)
      when "retry"
        status = own_status(message)
        job = @worker.retry_failed(status) or return reply(message, Formats.text("retry.empty"))

        forget(message)
        open_queue(message) if job.device
      else
        # Also removes the buttons that another program left at the bottom of the chat.
        reply(message, help, reply_markup: { remove_keyboard: true })
      end
    end

    # Tailscale and the devices can need some seconds to answer. The others must not wait for that.
    def devices(message)
      @background.call do
        guarded(message) do
          reply(message, device_list)
        rescue Devices::Error, Taildrop::Error => e
          status_for(message).finish(Formats.text("failed", error: e.message))
        end
      end
    end

    def files(message)
      show_files(own_status(message))
      forget(message)
    end

    # In a new message, or in place of the choice for one file.
    def show_files(status)
      files = @storage.all
      unfinished = @worker.unfinished
      return show_empty(status, Formats.text("files.empty")) if files.empty? && unfinished.empty?

      block = unfinished_block(unfinished)
      clean = [[{ text: Formats.text("buttons.clean", size: total(unfinished)), callback_data: "clean" }]] if block
      return menu(status, "#{Formats.text("files.empty")}\n\n#{block}", clean) if files.empty?

      text, buttons = numbered(files, per_row: 5, head: Formats.text("files.head"),
                                      tail: [block, Formats.text("files.tail")].compact.join("\n\n")) do |file, number|
        [Formats.text("files.file", number: number, title: Disk.title(file), left: time_left(file), devices: sent_to(file)), "file:#{file.folder}"]
      end
      menu(status, text, [*buttons, *clean])
    end

    # They can only be deleted, all together. Returns nil when there are none.
    def unfinished_block(files)
      return if files.empty?

      lines = files.first(BLOCK_LIMIT).map do |file|
        Formats.text("unfinished.file", file: file.name && Disk.name(file), size: Disk.human(file.bytes), ago: ago(file.time))
      end
      lines << Formats.text("more", count: files.size - BLOCK_LIMIT) if files.size > BLOCK_LIMIT
      "#{Formats.text("unfinished.head")}\n#{lines.join("\n\n")}"
    end

    def total(files) = Disk.human(files.sum(&:bytes))

    def ago(time)
      minutes = ((Time.now - time) / 60).floor
      return Formats.text("unfinished.minutes", minutes: minutes) if minutes < 60

      hours = minutes / 60
      hours < 48 ? Formats.text("unfinished.hours", hours: hours) : Formats.text("unfinished.days", days: hours / 24)
    end

    # Asks before it deletes the unfinished downloads.
    def confirm_clean(query, status)
      files = @worker.unfinished
      if files.empty?
        tapped(query, :nothing_left)
        return show_files(status)
      end

      answer(query)
      @cleaning[tap_key(query)] = files
      menu(status, Formats.text("unfinished.confirm", count: files.size, s: ("s" if files.size > 1).to_s, size: total(files)),
           [[{ text: Formats.text("buttons.yes_clean"), callback_data: "wipe" }],
            [{ text: Formats.text("buttons.back"), callback_data: "back" }]])
    end

    # Only what the question was about. After a restart of the bot it asks again.
    def clean(query, status)
      files = @cleaning.delete(tap_key(query)) or return confirm_clean(query, status)

      deleted, kept = @worker.delete_unfinished(files)
      @logger.info("Deleted #{deleted.size} unfinished downloads, kept #{kept.size}")
      if deleted.empty? && kept.empty?
        tapped(query, :nothing_left)
        return show_files(status)
      end

      answer(query)
      own_status(query.message).finish(
        Formats.text("unfinished.deleted", count: deleted.size, s: ("s" if deleted.size != 1).to_s, size: total(deleted),
                                           kept: (kept.size if kept.any?)), keep: :result
      )
      show_files(status)
    end

    # A line for each device that has the file, or nil when there is none.
    def sent_to(file)
      return unless file.delivered

      names = file.devices.empty? ? [Formats.text("files.unknown_device")] : file.devices
      names.map { |name| Formats.text("files.device", indent: INDENT, device: name) }.join("\n")
    end

    # "5h left". A file that is too old can still wait for the end of a download.
    def time_left(file)
      seconds = [file.until - Time.now, 0].max
      return Formats.text("files.minutes_left", minutes: (seconds / 60).ceil) if seconds <= 59 * 60

      Formats.text("files.hours_left", hours: (seconds / 3600).round.clamp(1..))
    end

    def status(message)
      show_queue(own_status(message, silent: true))
      forget(message)
    end

    # After the choice of a device: the queue is the only message that shows the transfer.
    # message: any message of the chat.
    def open_queue(message) = show_queue(own_status(message, silent: true), empty: false)

    # In a new message, or in place of the question of a cancel button. It stays until nothing is
    # left. A chat never has two, so an older one goes away.
    # empty: tell when nothing runs or waits.
    def show_queue(status, empty: true)
      if (list = queue_list(status.chat_id))
        menu(status, *list, stays: true)
        return unless status.message_id # Telegram did not take it

        replace_queue(status)
        Thread.new { keep_current(status) }
      elsif empty
        show_empty(status, [Formats.text("status.empty"), below_queue].compact.join("\n\n"))
      else
        close(status)
      end
    end

    def replace_queue(status)
      old = @menu_lock.synchronize do
        before = @queues[status.chat_id]
        @queues[status.chat_id] = status.message_id
        next if before == status.message_id

        @menus.delete(before)
        before
      end
      status_of(status.chat_id, message_id: old).remove
    end

    # In place of a list that has nothing to show.
    def show_empty(status, text)
      forget_menu(status)
      status.finish(text, keep: :result)
    end

    # Returns the text and the buttons, or nil when the queue is empty. Everybody sees all jobs,
    # but a cancel button only for those that they may cancel.
    # user: who sees the list. The chat with the bot has the same id as its user.
    def queue_list(user)
      jobs = @worker.jobs
      return if jobs.empty?

      numbered(jobs, per_row: 2, head: Formats.text("status.head"), tail: below_queue, button: "buttons.cancel_number") do |(job, step, reason), number|
        text = Formats.text("status.file", number: number, step: step || waiting(job))
        [[text, reason_line(reason, jobs)].compact.join("\n\n"), ("ask:#{job.id}" if job.cancellable_by?(user))]
      end
    end

    # A file that is already here only waits to be sent.
    def waiting(job)
      Formats.text(job.path ? "steps.waiting_to_send" : "steps.waiting_to_download", device: job.device&.title, title: Disk.title(job.file))
    end

    # reason: from Worker#jobs. The number is the one that the other job has in the same list.
    def reason_line(reason, jobs)
      return Formats.text("status.reason_any") if reason == :any

      index = reason && jobs.index { |job,| job.equal?(reason) }
      Formats.text("status.reason_number", number: keycaps(index + 1)) if index
    end

    def below_queue = [background, storage_line].compact.join("\n\n").then { |text| text unless text.empty? }

    # The cancelled files that the Telegram server still downloads, or nil. They alone do not keep
    # the queue open.
    def background
      files = @worker.background
      return if files.empty?

      more = Formats.text("more", count: files.size - BLOCK_LIMIT) if files.size > BLOCK_LIMIT
      [Formats.text("status.background"), *files.first(BLOCK_LIMIT).map { |file| Disk.title(file) }, more].compact.join("\n")
    end

    def storage_line
      Formats.text("status.storage", free: Disk.human(@disk.free))
    rescue StandardError => e
      @logger.warn("Could not read the free space (#{e.class})")
      nil # the list matters more
    end

    # Updates the message with the queue until it goes away or shows something else.
    def keep_current(status)
      loop do
        sleep(@refresh)
        text, buttons = queue_list(status.chat_id)
        shown = @menu_lock.synchronize do
          open?(status).tap { |open| status.show(text, buttons: buttons) if open && text }
        end
        break unless shown
        break close(status) unless text # nothing is left
      rescue StandardError => e
        log_unexpected(e) # and try again, because nothing else would remove the message
      end
    end

    def open?(status) = @menus[status.message_id].equal?(status)

    # The message has the full names, and each button only the number of its line. Telegram
    # cuts and centers the text of a button, so names there are hard to read.
    # The block gets the number, and returns the line and the data of the button, or nil for no button.
    # button: the format of its text.
    # Returns the text and the buttons, which are nil when there are none.
    def numbered(items, per_row:, head:, tail: nil, button: "buttons.number")
      rows = items.first(LIST_LIMIT).each_with_index.map do |item, index|
        number = keycaps(index + 1)
        line, data = yield item, number
        [line, ({ text: Formats.text(button, number: number), callback_data: data } if data)]
      end
      text = joined(rows, items.size, head, tail)
      while text.encode("UTF-16LE").bytesize / 2 > TEXT_LIMIT && rows.size > 1 # Telegram counts like this
        rows.pop
        text = joined(rows, items.size, head, tail)
      end
      buttons = rows.filter_map(&:last).each_slice(per_row).to_a
      [text, (buttons if buttons.any?)]
    end

    def joined(rows, count, head, tail)
      more = Formats.text("more", count: count - rows.size) if count > rows.size
      [head, *rows.map(&:first), more, tail].compact.join("\n\n")
    end

    def keycaps(number) = number.digits.reverse.map { |digit| "#{digit}\uFE0F\u20E3" }.join # 1️⃣

    # Nothing stops before the user says yes. The button has the id of the job, so a late
    # tap can never stop another one.
    # Without an answer the queue comes back.
    def confirm(status, job)
      late = -> { show_queue(status, empty: false) }
      menu(status, Formats.text("confirm_cancel", title: Disk.title(job.file), device: job.device&.title),
           [[{ text: Formats.text("buttons.yes_cancel"), callback_data: "stop:#{job.id}" }],
            [{ text: Formats.text("buttons.no_cancel"), callback_data: "close" }]], late: late)
    end

    # Shows a list with buttons, which goes away when nobody taps one.
    # late: what to do instead of that. stays: it does not go away.
    def menu(status, text, buttons, late: -> { close(status) }, stays: false)
      @menu_lock.synchronize do
        status.show(text, buttons: buttons)
        @menus[status.message_id] = status
      end
      return if stays

      Thread.new do
        sleep(@settings.keep_seconds(:list))
        late.call if open?(status)
      end
    end

    def close(status)
      forget_menu(status)
      status.remove
    end

    def forget_menu(status)
      @menu_lock.synchronize do
        @menus.delete(status.message_id)
        @queues.delete(status.chat_id) if @queues[status.chat_id] == status.message_id
      end
    end

    def menu_button(query)
      question = query.message
      status = status_of(question.chat.id, message_id: question.message_id)
      action, id, device_id = query.data.split(":", 3)
      case action
      when "file", "send"
        file = @storage.find(id) or return answer(query, Formats.error(:not_kept))
        action == "file" ? choose(query, status, file) : send_again(query, status, file, device_id)
      when "drop"
        @storage.delete(id)
        tapped(query, :deleted)
        show_files(status)
      when "clean" then confirm_clean(query, status)
      when "wipe" then clean(query, status)
      when "back"
        @cleaning.delete(tap_key(query))
        answer(query)
        show_files(status)
      when Keyboard::OWNER
        answer(query) # nothing else, it is only a heading
      when "ask"
        job, = @worker.jobs.find { |found, _step| found.id == id }
        return tapped(query, :not_allowed) if job && !job.cancellable_by?(query.from.id)

        job ? answer(query) : tapped(query, :ended)
        job ? confirm(status, job) : close(status)
      when "stop"
        # Checked again: the device can have changed since the question.
        case @worker.cancel(id, by: query.from.id)
        when nil then tapped(query, :ended)
        when :refused then tapped(query, :not_allowed)
        else answer(query)
        end
        show_queue(status)
      when "close"
        answer(query)
        show_queue(status)
      end
    end

    def choose(query, status, file)
      @answered.delete(tap_key(query)) # the same message can send one file after the other
      buttons = Keyboard.devices(@devices.all, "send:#{file.folder}:") <<
                [{ text: Formats.text("buttons.back"), callback_data: "back" },
                 { text: Formats.text("buttons.delete"), callback_data: "drop:#{file.folder}" }]
      text = Formats.text("kept_file", title: Disk.title(file), question: Formats.text("question"))
      menu(status, Keyboard.widen(text, buttons), buttons)
      answer(query)
    end

    def send_again(query, status, file, device_id)
      device = @devices.find(device_id) or return tapped(query, :old_button)
      return answer(query) unless first_tap?(query)

      answer(query)
      @worker.add(file, device, own_status(query.message), path: file.path)
      show_files(status)
      open_queue(query.message)
    end

    # A quick second tap can arrive before the buttons are gone.
    def first_tap?(query)
      return false if @answered[tap_key(query)]

      @answered[tap_key(query)] = true
    end

    def tap_key(query) = [query.message.chat.id, query.message.message_id]

    def source(message) = IncomingFile.from_message(message) || Link.from_message(message)

    # Starts the download and asks for the device meanwhile. Nobody has to answer.
    # The question is a reply to the file. So the button brings the file back with it,
    # and it still works after a restart of the bot.
    def ask(status, file)
      buttons = Keyboard.devices(@devices.all, DEVICE) << [{ text: Formats.text("buttons.cancel"), callback_data: CANCEL }]
      @worker.add(file, nil, status, buttons: buttons)
    end

    # Downloads only when the link leads to a file.
    def check(status, link)
      status.show(Formats.text("checking_link"))
      checked = @web.check(link)
      ask(status, link.with(name: checked.name, size: checked.size)) # the real address can expire
    rescue WebDownload::Error => e
      status.finish(Formats.text("ended.link_failed", title: nil, error: e.message))
    rescue Devices::Error => e
      status.finish(Formats.text("failed", error: e.message))
    rescue StandardError => e
      log_unexpected(e)
      status.finish(Formats.text("failed", error: Formats.error(:unexpected)))
    end

    # message: from the user. message_id: of the bot's message, when there is one already.
    def status_for(message, message_id: nil)
      StatusMessage.new(api: @api, chat_id: message.chat.id, reply_to: message.message_id, message_id: message_id,
                        settings: @settings, logger: @logger)
    end

    # A new message that is not a reply: the message of a command is deleted at once.
    def own_status(message, **options) = status_of(message.chat.id, **options)

    def status_of(chat_id, **options) = StatusMessage.new(api: @api, chat_id: chat_id, settings: @settings, logger: @logger, **options)

    def forget(message) = status_for(message, message_id: message.message_id).remove

    def button(query)
      return menu_button(query) if query.data.match?(MENU)

      question = query.message
      return tapped(query, :already_downloaded) if @worker.kept?(question.message_id)

      job = @worker.asking(question.message_id)
      original = question.reply_to_message if question.respond_to?(:reply_to_message)
      file = source(original) if original
      return tapped(query, :old_button) unless job || file

      device = @devices.find(query.data.delete_prefix(DEVICE)) unless query.data == CANCEL
      return tapped(query, :old_button) unless device || query.data == CANCEL

      return tapped(query, :not_allowed) if job && !device && !job.cancellable_by?(query.from.id)
      return answer(query) unless first_tap?(query)

      answer(query)
      if job
        return @worker.cancel(job.id, by: query.from.id) unless device

        return @worker.choose(job, device) && open_queue(question)
      end

      # The bot was restarted and does not know the question any more.
      status = status_for(original, message_id: question.message_id)
      return status.finish(Formats.text("ended.cancelled", owner: nil, title: Disk.title(file))) unless device

      @worker.add(file, device, status)
      open_queue(question)
    rescue Devices::Error => e
      answer(query, e.message)
    end

    def help
      commands = COMMANDS.map do |name|
        Formats.text("start.command", name: name, icon: Formats.text("commands.#{name}.icon"), text: Formats.text("commands.#{name}.text"))
      end
      [Formats.text("start.head"), *commands].join(gap(:owners))
    end

    # The line breaks between two points of a list.
    def gap(kind) = "\n" * (@settings.blank_lines(kind) + 1)

    def device_list
      groups = @taildrop.online(@devices.all).group_by { |device, _online| device.owner }
      groups.flat_map do |owner, devices|
        lines = devices.map do |device, online|
          Formats.text(owner ? "devices.device" : "devices.device_without_owner",
                       label: device.label, state: Formats.text(online ? "devices.online" : "devices.offline"))
        end
        next lines unless owner # each is a point of its own

        "#{Formats.text('devices.owner', owner: owner)}\n#{lines.map { |line| INDENT + line }.join(gap(:devices))}"
      end.join(gap(:owners))
    end

    # key: under "taps" in the formats.
    def tapped(query, key) = answer(query, Formats.text("taps.#{key}"))

    # Telegram refuses the answer when the tap is too old. That must not stop the job.
    def answer(query, text = nil)
      @api.answer_callback_query(callback_query_id: query.id, text: text)
    rescue Telegram::Bot::Exceptions::ResponseError, Faraday::Error => e
      @logger.warn("Could not answer a button (#{e.class})")
    end

    def reply(message, text, **options)
      sent = @api.send_message(chat_id: message.chat.id, text: text, **options)
      status_for(message, message_id: sent.message_id).clean_up(keep: :result)
    end
  end
end
