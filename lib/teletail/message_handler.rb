require_relative "devices"
require_relative "incoming_file"
require_relative "link"
require_relative "status_message"
require_relative "taildrop"

module TeleTail
  # Decides what to do with each Telegram message and each pressed button.
  class MessageHandler
    UPDATES = %w[message callback_query].freeze
    HELP = <<~TEXT.freeze
      Send me one of these and choose a device:
      📎 a file of any size
      🔗 a direct download link (https://...)

      /devices shows who is online.
    TEXT
    OLD_BUTTON = "This button is old. Send the file or link again.".freeze
    INDENT = ("\u2003" * 2).freeze # wide spaces, which Telegram does not remove
    CANCEL = "cancel".freeze
    DEVICE = "to:".freeze

    def initialize(api:, worker:, devices:, taildrop:, allowed_ids:, logger:)
      @api = api
      @worker = worker
      @devices = devices
      @taildrop = taildrop
      @allowed_ids = allowed_ids
      @logger = logger
      @answered = {} # questions that already got their tap
    end

    # This bot has no command menu. Another program may have set one for the same bot.
    def remove_menu
      @api.delete_my_commands
    rescue Telegram::Bot::Exceptions::ResponseError, Faraday::Error => e
      @logger.warn("Could not remove the command menu (#{e.class})")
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
      if (file = source(message))
        ask(message, file)
      elsif message.text.to_s.start_with?("/devices")
        reply(message, device_list)
      else
        # Also removes the buttons that another program left at the bottom of the chat.
        reply(message, HELP, reply_markup: { remove_keyboard: true })
      end
    rescue Devices::Error, Taildrop::Error => e
      reply(message, "❌ #{e.message}")
    end

    def source(message) = IncomingFile.from_message(message) || Link.from_message(message)

    # The question is a reply to the file. So the button brings the file back with it,
    # and it still works after a restart of the bot.
    def ask(message, file)
      buttons = @devices.all.map { |device| [{ text: device.label, callback_data: "#{DEVICE}#{device.id}" }] }
      buttons << [{ text: "✖️ Cancel", callback_data: CANCEL }]
      status = StatusMessage.new(api: @api, chat_id: message.chat.id, reply_to: message.message_id, logger: @logger)
      status.show("📥 #{file.name}\nWhere should it go?", buttons: buttons)
    end

    def button(query)
      question = query.message
      file = source(question.reply_to_message) if question.respond_to?(:reply_to_message) && question.reply_to_message
      return answer(query, OLD_BUTTON) unless file

      status = StatusMessage.new(api: @api, chat_id: question.chat.id, message_id: question.message_id,
                                 reply_to: question.reply_to_message.message_id, logger: @logger)
      device = @devices.find(query.data.delete_prefix(DEVICE)) unless query.data == CANCEL
      return answer(query, OLD_BUTTON) unless device || query.data == CANCEL

      # A quick second tap can arrive before the buttons are gone.
      key = [question.chat.id, question.message_id]
      return answer(query) if @answered[key]

      @answered[key] = true
      answer(query)
      device ? @worker.add(file, device, status) : status.show("✖️ Cancelled: #{file.name}")
    rescue Devices::Error => e
      answer(query, e.message)
    end

    def device_list
      groups = @taildrop.online(@devices.all).group_by { |device, _online| device.owner }
      groups.map do |owner, devices|
        lines = devices.map { |device, online| "#{device.label}: #{online ? 'online' : 'offline'}" }
        next lines.map { |line| "• #{line}" }.join("\n\n") unless owner

        "• #{owner}\n#{lines.map { |line| INDENT + line }.join("\n\n")}"
      end.join("\n\n\n")
    end

    # Telegram refuses the answer when the tap is too old. That must not stop the job.
    def answer(query, text = nil)
      @api.answer_callback_query(callback_query_id: query.id, text: text)
    rescue Telegram::Bot::Exceptions::ResponseError, Faraday::Error => e
      @logger.warn("Could not answer a button (#{e.class})")
    end

    def reply(message, text, **options) = @api.send_message(chat_id: message.chat.id, text: text, **options)
  end
end
