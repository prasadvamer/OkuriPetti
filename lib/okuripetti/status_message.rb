require "telegram/bot"

module OkuriPetti
  # One message in the chat that is edited while a job runs.
  class StatusMessage
    TRIES = 3

    attr_reader :chat_id, :message_id

    def initialize(api:, chat_id:, settings:, logger:, reply_to: nil, message_id: nil, silent: false, pause: 3)
      @api = api
      @chat_id = chat_id
      @settings = settings
      @reply_to = reply_to
      @message_id = message_id # of a message that is already there
      @silent = silent # comes without a sound
      @logger = logger
      @pause = pause # seconds before another try
    end

    # A problem with the status must never stop the job itself.
    # buttons: rows of { text:, callback_data: }. An edit without buttons removes them.
    def show(text, buttons: nil)
      return if text == @text || quiet_for.positive?

      options = { chat_id: @chat_id, text: text, link_preview_options: { is_disabled: true } }
      options[:reply_markup] = { inline_keyboard: buttons } if buttons
      if @message_id
        @api.edit_message_text(message_id: @message_id, **options)
      else
        options[:reply_parameters] = { message_id: @reply_to, allow_sending_without_reply: true } if @reply_to
        options[:disable_notification] = true if @silent
        sent = @api.send_message(**options)
        @message_id = sent.message_id
      end
      @text = text
    rescue Telegram::Bot::Exceptions::ResponseError, Faraday::Error => e
      slow_down(e)
      @logger.warn("Could not update the status message (#{e.class})")
    end

    # For the last status of a job, which should not get lost.
    # keep: :error or :result, how long it stays, see Settings.
    def finish(text, keep: :error)
      TRIES.times do |count|
        sleep([count.positive? ? @pause : 0, quiet_for].max)
        show(text)
        break if @text == text
      end
      clean_up(keep: keep)
    end

    # Leaves nothing in the chat: the user's message goes now, and this one after
    # some seconds, so that it can still be read. Not earlier, because the button of a question
    # needs the user's message.
    def clean_up(keep:)
      delete(@reply_to)
      Thread.new do
        sleep(@settings.keep_seconds(keep))
        remove
      end
    end

    def remove = delete(@message_id)

    # Removes the message. The next text comes in a new one.
    def start_over
      old = @message_id
      @message_id = @text = nil
      delete(old)
    end

    private

    # Telegram says how long we must wait after too many edits (error 429).
    def slow_down(error)
      return unless error.is_a?(Telegram::Bot::Exceptions::ResponseError) && error.error_code.to_i == 429

      @quiet_until = clock + (error.data.dig("parameters", "retry_after") || 5).clamp(0, 60)
    end

    def quiet_for = [(@quiet_until || 0) - clock, 0].max

    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # Telegram allows this for messages that are younger than 48 hours.
    def delete(message_id)
      return unless message_id

      tries = 0
      begin
        @api.delete_message(chat_id: @chat_id, message_id: message_id)
      rescue Telegram::Bot::Exceptions::ResponseError, Faraday::Error => e
        refused = e.is_a?(Telegram::Bot::Exceptions::ResponseError) && e.error_code.to_i == 400 # too old or already gone
        if !refused && (tries += 1) < TRIES
          sleep(@pause)
          retry
        end
        @logger.warn("Could not delete a message (#{e.class})")
      end
    end
  end
end
