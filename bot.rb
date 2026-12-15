# TeleTail: entry point. Start it with: docker compose up

$stdout.sync = true # show log lines immediately

require "fileutils"
require "logger"
require "telegram/bot"
require_relative "lib/teletail/devices"
require_relative "lib/teletail/message_handler"
require_relative "lib/teletail/settings"
require_relative "lib/teletail/storage"
require_relative "lib/teletail/taildrop"
require_relative "lib/teletail/worker"

missing = %w[BOT_TOKEN BOT_API_URL STAGING_DIR].select { |name| ENV[name].to_s.strip.empty? }
abort "Missing settings: #{missing.join(', ')}. Fill them in (see .env.example)." if missing.any?

token = ENV["BOT_TOKEN"].strip
api_url = ENV["BOT_API_URL"]
staging_dir = ENV["STAGING_DIR"]
allowed_ids = ENV["ALLOWED_USER_IDS"].to_s.split(",").map(&:to_i).select(&:positive?)

level = ENV["LOG_LEVEL"].to_s.strip
logger = Logger.new($stdout, level: level.empty? ? "info" : level)
logger.formatter = ->(severity, time, _, text) { "#{time.strftime('%F %T')} #{severity.ljust(5)} #{text}\n" }
logger.warn("ALLOWED_USER_IDS is empty: every message is ignored") if allowed_ids.empty?

settings = TeleTail::Settings.new(File.join(__dir__, "settings.yaml"), logger: logger)
devices = TeleTail::Devices.new(File.join(__dir__, "devices.yaml"))
begin
  logger.info("Devices: #{devices.all.map(&:id).join(', ')}")
rescue TeleTail::Devices::Error => e
  abort e.message
end

FileUtils.mkdir_p(staging_dir)

# A long-polling request stays open for 20 seconds, so allow a bit more than that.
Telegram::Bot.configure { |config| config.connection_timeout = 30 }
bot = Telegram::Bot::Client.new(token, url: api_url, allowed_updates: TeleTail::MessageHandler::UPDATES)

taildrop = TeleTail::Taildrop.new
disk = TeleTail::Disk.new([staging_dir, __dir__])
web = TeleTail::WebDownload.new(staging_dir: staging_dir, logger: logger, space_left: disk.method(:free))
server_dirs = File.join(File.dirname(staging_dir), token, "*") # inside are documents, videos, temp and so on
storage = TeleTail::Storage.new(staging_dir, settings: settings, server_dirs: server_dirs, logger: logger)
worker = TeleTail::Worker.new(
  download: TeleTail::TelegramDownload.new(token: token, api_url: api_url, staging_dir: staging_dir, logger: logger),
  web: web,
  disk: disk,
  taildrop: taildrop,
  storage: storage,
  logger: logger
)
worker.start
handler = TeleTail::MessageHandler.new(api: bot.api, worker: worker, web: web, devices: devices, taildrop: taildrop,
                                       storage: storage, settings: settings, allowed_ids: allowed_ids, logger: logger)

begin
  logger.info("Connected as @#{bot.api.get_me.username}. Send the bot a file or a link!")
  handler.remove_menu
  bot.listen { |message| handler.handle(message) }
rescue Telegram::Bot::Exceptions::ResponseError => e
  abort "Telegram rejected BOT_TOKEN. Check it in .env." if [401, 404].include?(e.error_code.to_i)
  logger.error("Telegram error #{e.error_code}, retrying in 5 seconds")
  sleep 5
  retry
rescue Faraday::Error => e
  logger.error("Cannot reach the Bot API server (#{e.class}), retrying in 5 seconds")
  sleep 5
  retry
rescue Interrupt
  logger.info("Stopped")
end
