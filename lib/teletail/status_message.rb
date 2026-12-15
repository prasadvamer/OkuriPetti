require "telegram/bot"

module TeleTail
  # One message in the chat that is edited while a job runs.
  class StatusMessage
    def initialize(api:, chat_id:, logger:, reply_to: nil, message_id: nil)
      @api = api
      @chat_id = chat_id
      @reply_to = reply_to
      @message_id = message_id # of a message that is already there
      @logger = logger
    end

    # A problem with the status must never stop the job itself.
    # buttons: rows of { text:, callback_data: }. An edit without buttons removes them.
    def show(text, buttons: nil)
      return if text == @text

      options = { chat_id: @chat_id, text: text, link_preview_options: { is_disabled: true } }
      options[:reply_markup] = { inline_keyboard: buttons } if buttons
      if @message_id
        @api.edit_message_text(message_id: @message_id, **options)
      else
        sent = @api.send_message(**options,
                                 reply_parameters: { message_id: @reply_to, allow_sending_without_reply: true })
        @message_id = sent.message_id
      end
      @text = text
    rescue Telegram::Bot::Exceptions::ResponseError, Faraday::Error => e
      @logger.warn("Could not update the status message (#{e.class})")
    end

    # For the last status of a job, which should not get lost.
    def finish(text, tries: 3, pause: 3)
      tries.times do |count|
        sleep(pause) if count.positive?
        show(text)
        break if @text == text
      end
    end

    # Removes the user's message now, and this one after some seconds, so that the result
    # can still be read. Telegram allows this for messages that are younger than 48 hours.
    def clear(after: 60)
      delete(@reply_to)
      Thread.new do
        sleep(after)
        delete(@message_id)
      end
    end

    private

    def delete(message_id)
      @api.delete_message(chat_id: @chat_id, message_id: message_id) if message_id
    rescue Telegram::Bot::Exceptions::ResponseError, Faraday::Error => e
      @logger.warn("Could not delete a message (#{e.class})")
    end
  end
end
