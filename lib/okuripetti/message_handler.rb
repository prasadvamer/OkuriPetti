require_relative "devices"
require_relative "disk"
require_relative "incoming_file"
require_relative "link"
require_relative "status_message"
require_relative "storage"
require_relative "taildrop"
require_relative "text"
require_relative "web_download"
require_relative "worker"

module OkuriPetti
  # Decides what to do with each Telegram message and each pressed button.
  class MessageHandler
    UPDATES = %w[message callback_query].freeze
    HELP = "Send me any 📁 File or 🔗 Link".freeze
    # name => [icon, what it does]. For /start and for the menu.
    COMMANDS = {
      "files" => ["📗", "sends a file to a device"],
      "status" => ["⏳", "shows current file status"],
      "devices" => ["📱", "shows connected devices & status"],
      "retry" => ["🔁", "tries the last failed one again"]
    }.freeze
    OLD_BUTTON = "This button is old. Send the file or link again.".freeze
    FILE_GONE = "This file is not kept any more.".freeze
    DOWNLOADED = "Already downloaded. Send it with /files.".freeze
    ENDED = "This one has already ended.".freeze
    LIST_LIMIT = 15 # with long names, more do not fit into one message
    INDENT = ("\u2003" * 2).freeze # wide spaces, which Telegram does not remove
    CANCEL = "cancel".freeze
    DEVICE = "to:".freeze
    MENU = /\A(file|send|drop|ask|stop|close)\b/

    # web: checks a link before it gets into the queue.
    # background: runs a block in another thread. The tests run it at once.
    # refresh: seconds between two updates of the /status message.
    def initialize(api:, worker:, web:, devices:, taildrop:, storage:, settings:, allowed_ids:, logger:,
                   background: ->(&work) { Thread.new(&work) }, refresh: 3)
      @api = api
      @worker = worker
      @web = web
      @background = background
      @refresh = refresh
      @devices = devices
      @taildrop = taildrop
      @storage = storage
      @settings = settings
      @allowed_ids = allowed_ids
      @logger = logger
      @answered = {} # questions that already got their tap
      @menus = {} # lists with buttons that go away when nobody taps
      @menu_lock = Mutex.new # so that an update of /status cannot replace what came after a tap
    end

    # The menu button next to the text field of Telegram.
    def set_menu
      entries = { "start" => ["👋", "shows all commands"], **COMMANDS }
      @api.set_my_commands(commands: entries.map { |name, (icon, text)| { command: name, description: "#{icon} #{text.capitalize}" } })
    rescue Telegram::Bot::Exceptions::ResponseError, Faraday::Error => e
      @logger.warn("Could not set the command menu (#{e.class})")
    end

    def handle(update)
      return unless update.respond_to?(:from) && update.from
      return @logger.info("Ignored a message from user #{update.from.id}") unless @allowed_ids.include?(update.from.id)

      case update
      when Telegram::Bot::Types::Message then message(update) if update.chat.type == "private"
      when Telegram::Bot::Types::CallbackQuery then button(update)
      end
    rescue Telegram::Bot::Exceptions::ResponseError, Faraday::Error => e
      @logger.error("Could not answer (#{e.class})")
    end

    private

    def message(message)
      if (file = IncomingFile.from_message(message))
        ask(status_for(message), file)
      elsif (link = Link.from_message(message))
        # A slow server must not stop the bot from answering other messages.
        @background.call { check(status_for(message), link) }
      else
        command(message)
      end
    rescue Devices::Error, Taildrop::Error => e
      status_for(message).finish("❌ #{e.message}")
    end

    def command(message)
      case message.text.to_s[%r{\A/(\w+)}, 1]
      when "devices" then reply(message, device_list)
      when "files" then files(message)
      when "status" then status(message)
      when "retry"
        status = own_status(message)
        @worker.retry_failed(status) ? forget(message) : reply(message, "No 📁 File or 🔗 Link to retry now.")
      else
        # Also removes the buttons that another program left at the bottom of the chat.
        reply(message, help, reply_markup: { remove_keyboard: true })
      end
    end

    def files(message)
      files = @storage.all
      return reply(message, "No 📁 File is kept now.") if files.empty?

      list = numbered(files, per_row: 5, head: "📗 Kept files\n✅ already delivered  ❌ not yet",
                             tail: "Select a file with the numbers below.") do |file|
        ["#{file.delivered ? '✅' : '❌'} #{Disk.title(file)}", "file:#{file.folder}"]
      end
      menu(own_status(message), *list)
      forget(message)
    end

    def status(message)
      list = queue_list
      return reply(message, "No 📁 File or 🔗 Link is waiting to be sent now.") unless list

      status = own_status(message)
      menu(status, *list)
      forget(message)
      Thread.new { keep_current(status) }
    end

    # Returns the text and the buttons, or nil when the queue is empty.
    def queue_list
      jobs = @worker.jobs
      return if jobs.empty?

      numbered(jobs, per_row: 2, head: "Current Queue", button: " 🛑 Cancel") do |job, step|
        [step || Text.file("⏳ Waiting:", Disk.title(job.file)), "ask:#{job.id}"]
      end
    end

    # Updates the /status message until it goes away or shows something else.
    def keep_current(status)
      loop do
        sleep(@refresh)
        text, buttons = queue_list
        shown = @menu_lock.synchronize do
          open?(status).tap { |open| status.show(text, buttons: buttons) if open && text }
        end
        break unless shown
        break close(status) unless text # nothing is left
      end
    end

    def open?(status) = @menus[status.message_id].equal?(status)

    # The message has the full names, and each button only the number of its line. Telegram
    # cuts and centers the text of a button, so names there are hard to read.
    # The block returns the line and the data of the button.
    # Returns the text and the buttons.
    def numbered(items, per_row:, head:, tail: nil, button: "")
      rows = items.first(LIST_LIMIT).each_with_index.map do |item, index|
        line, data = yield item
        number = (index + 1).digits.reverse.map { |digit| "#{digit}\uFE0F\u20E3" }.join # 1️⃣
        ["#{number} #{line}", { text: "#{number}#{button}", callback_data: data }]
      end
      more = "… and #{items.size - LIST_LIMIT} more" if items.size > LIST_LIMIT
      [[head, *rows.map(&:first), more, tail].compact.join("\n\n"), rows.map(&:last).each_slice(per_row).to_a]
    end

    # Nothing stops before the user says yes. The button has the id of the job, so a late
    # tap can never stop another one.
    def confirm(status, job)
      menu(status, Text.file("🛑 Cancel this one?", Disk.title(job.file), job.device && "For #{job.device.title}"),
           [[{ text: "🛑 Yes, cancel", callback_data: "stop:#{job.id}" }],
            [{ text: "🟢 No, keep it", callback_data: "close" }]])
    end

    # Shows a list with buttons, which goes away when nobody taps one.
    def menu(status, text, buttons)
      @menu_lock.synchronize do
        status.show(text, buttons: buttons)
        @menus[status.message_id] = status
      end
      Thread.new do
        sleep(@settings.keep_seconds(:list))
        close(status) if open?(status)
      end
    end

    def close(status)
      @menu_lock.synchronize { @menus.delete(status.message_id) }
      status.remove
    end

    def menu_button(query)
      question = query.message
      status = StatusMessage.new(api: @api, chat_id: question.chat.id, message_id: question.message_id,
                                 settings: @settings, logger: @logger)
      action, id, device_id = query.data.split(":", 3)
      case action
      when "file", "send"
        file = @storage.find(id) or return answer(query, FILE_GONE)
        action == "file" ? choose(query, status, file) : send_again(query, status, file, device_id)
      when "drop"
        @storage.delete(id)
        answer(query, "Deleted")
        close(status)
      when "ask"
        job, = @worker.jobs.find { |found, _step| found.id == id }
        answer(query, job ? nil : ENDED)
        job ? confirm(status, job) : close(status)
      when "stop"
        answer(query, @worker.cancel(id) ? nil : ENDED)
        close(status)
      when "close"
        answer(query)
        close(status)
      end
    end

    def choose(query, status, file)
      buttons = device_buttons("send:#{file.folder}:") << [{ text: "🗑 Delete this file", callback_data: "drop:#{file.folder}" }]
      menu(status, Text.file("📗 Kept file:", Disk.title(file), Worker::QUESTION), buttons)
      answer(query)
    end

    def send_again(query, status, file, device_id)
      device = @devices.find(device_id) or return answer(query, OLD_BUTTON)
      return answer(query) unless first_tap?(query)

      @menus.delete(status.message_id) # it shows the job from now on
      answer(query)
      @worker.add(file, device, status, path: file.path)
    end

    # A quick second tap can arrive before the buttons are gone.
    def first_tap?(query)
      key = [query.message.chat.id, query.message.message_id]
      return false if @answered[key]

      @answered[key] = true
    end

    def device_buttons(prefix)
      @devices.all.map { |device| [{ text: device.title, callback_data: prefix + device.id }] }
    end

    def source(message) = IncomingFile.from_message(message) || Link.from_message(message)

    # Starts the download and asks for the device meanwhile. Nobody has to answer.
    # The question is a reply to the file. So the button brings the file back with it,
    # and it still works after a restart of the bot.
    def ask(status, file)
      buttons = device_buttons(DEVICE) << [{ text: "🛑 Cancel", callback_data: CANCEL }]
      @worker.add(file, nil, status, buttons: buttons)
    end

    # Downloads only when the link leads to a file.
    def check(status, link)
      status.show("🔎 Checking the link")
      checked = @web.check(link)
      ask(status, link.with(name: checked.name, size: checked.size)) # the real address can expire
    rescue WebDownload::Error => e
      status.finish("❌ Link failed: #{e.message}")
    rescue Devices::Error => e
      status.finish("❌ #{e.message}")
    rescue StandardError => e
      @logger.error("#{e.class} in #{e.backtrace&.first}")
      status.finish("❌ Failed: unexpected error, see the log")
    end

    # message: from the user. message_id: of the bot's message, when there is one already.
    def status_for(message, message_id: nil)
      StatusMessage.new(api: @api, chat_id: message.chat.id, reply_to: message.message_id, message_id: message_id,
                        settings: @settings, logger: @logger)
    end

    # For the answer to a command, whose message is deleted at once.
    def own_status(message)
      StatusMessage.new(api: @api, chat_id: message.chat.id, settings: @settings, logger: @logger)
    end

    def forget(message) = status_for(message, message_id: message.message_id).remove

    def button(query)
      return menu_button(query) if query.data.match?(MENU)

      question = query.message
      return answer(query, DOWNLOADED) if @worker.kept?(question.message_id)

      job = @worker.asking(question.message_id)
      original = question.reply_to_message if question.respond_to?(:reply_to_message)
      file = source(original) if original
      return answer(query, OLD_BUTTON) unless job || file

      device = @devices.find(query.data.delete_prefix(DEVICE)) unless query.data == CANCEL
      return answer(query, OLD_BUTTON) unless device || query.data == CANCEL

      return answer(query) unless first_tap?(query)

      answer(query)
      return device ? @worker.choose(job, device) : @worker.cancel(job.id) if job

      # The bot was restarted and does not know the question any more.
      status = status_for(original, message_id: question.message_id)
      device ? @worker.add(file, device, status) : status.finish("🛑 Cancelled")
    rescue Devices::Error => e
      answer(query, e.message)
    end

    def help = [HELP, *COMMANDS.map { |name, (icon, text)| "#{icon} /#{name} #{text}" }].join(gap(:owners))

    # The line breaks between two points of a list.
    def gap(kind) = "\n" * (@settings.blank_lines(kind) + 1)

    def device_list
      groups = @taildrop.online(@devices.all).group_by { |device, _online| device.owner }
      groups.flat_map do |owner, devices|
        lines = devices.map { |device, online| "#{device.label}: #{online ? 'online' : 'offline'}" }
        next lines.map { |line| "• #{line}" } unless owner # each is a point of its own

        "• #{owner}\n#{lines.map { |line| INDENT + line }.join(gap(:devices))}"
      end.join(gap(:owners))
    end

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
