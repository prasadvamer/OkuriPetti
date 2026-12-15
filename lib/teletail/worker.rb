require "fileutils"
require_relative "disk"
require_relative "taildrop"
require_relative "link"
require_relative "telegram_download"
require_relative "web_download"

module TeleTail
  # Runs the jobs one after the other.
  class Worker
    Job = Data.define(:file, :device, :status)

    def initialize(download:, web:, disk:, taildrop:, logger:)
      @download = download
      @web = web
      @disk = disk
      @taildrop = taildrop
      @logger = logger
      @jobs = Queue.new
      @busy = false
    end

    def add(file, device, status)
      waiting = @jobs.size + (@busy ? 1 : 0)
      status.show("📥 For #{device.label}: #{title(file)}#{"\nWaiting for #{waiting} other file(s)" if waiting.positive?}")
      @jobs << Job.new(file: file, device: device, status: status)
    end

    def start
      Thread.new do
        loop do
          job = @jobs.pop
          @busy = true
          run(job)
        ensure
          @busy = false
        end
      end
    end

    # An error never names the file or the link.
    def run(job)
      job.status.show("🔎 Checking: #{title(job.file)}")
      job = job.with(file: @web.check(job.file)) if job.file.is_a?(Link)
      path = fetch(job)
      deliver(path, job) if path
    rescue WebDownload::Error => e
      @logger.error("Link failed: #{e.message}")
      job.status.finish("❌ Link failed: #{e.message}")
    rescue StandardError => e
      @logger.error("#{e.class} in #{e.backtrace&.first}")
      job.status.finish("❌ Failed: unexpected error, see the log")
    end

    private

    # Returns the path of the staged file, or nil when the download failed.
    def fetch(job)
      file = job.file
      percent = nil
      @disk.check(file.size) if file.size
      job.status.show("⬇️ Downloading: #{title(file)}")
      path = (file.is_a?(Link) ? @web : @download).call(file) do |bytes|
        percent = [bytes * 100 / file.size, 99].min if file.size&.positive?
        job.status.show("⬇️ Downloading #{percent ? "#{percent}%" : Disk.human(bytes)}: #{title(file)}")
      end
      @logger.info("Staged #{path}")
      path
    rescue Disk::NotEnoughSpace => e
      job.status.finish("❌ #{e.message}")
      nil
    rescue TelegramDownload::Error, WebDownload::Error => e
      @logger.error("Download failed: #{e.message}")
      job.status.finish("❌ Download failed#{" at #{percent}%" if percent}: #{e.message}")
      nil
    end

    # The staged copy is deleted only after the device has the whole file.
    def deliver(path, job)
      label = job.device.label
      job.status.show("📤 Sending to #{label}: #{title(job.file)}")
      @taildrop.send_file(path, job.device) do |percent|
        job.status.show("📤 Sending to #{label} #{percent}%: #{title(job.file)}")
      end
      FileUtils.rm_rf(File.dirname(path))
      @logger.info("Delivered to #{job.device.id}")
      job.status.finish("✅ Delivered to #{label}: #{title(job.file)}", keep: :result)
    rescue Taildrop::Error => e
      folder = File.basename(File.dirname(path))
      @logger.error("Delivery failed: #{e.message}. The file is in #{folder}")
      job.status.finish("❌ Not delivered: #{e.message}\n\nThe file is kept on the home machine in data/staging/#{folder}")
    end

    def title(file) = [file.name, file.size && "(#{Disk.human(file.size)})"].compact.join(" ")
  end
end
