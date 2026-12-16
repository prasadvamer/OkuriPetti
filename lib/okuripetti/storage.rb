require "fileutils"

module OkuriPetti
  # The downloaded files. Each one has its own folder in staging: <8 letters>/<name>.
  # They stay for some hours, so that they can be sent to another device or sent again.
  class Storage
    # delivered: at least one device has the file. devices: the names of those that we know.
    # until: when sweep may delete the file.
    Kept = Data.define(:path, :name, :size, :delivered, :devices, :until) do
      def initialize(devices: [], **others) = super

      def folder = File.basename(File.dirname(path))
    end
    FOLDER = /\A\h{8}\z/
    # A line for each device that has the file. Empty when it was sent by an older version.
    MARK = ".delivered".freeze # its time is the time of the last delivery. No downloaded file starts with a dot.

    # server_dirs: a pattern for the folders where the Bot API server puts its own files.
    def initialize(dir, settings:, logger:, server_dirs: nil)
      @dir = dir
      @settings = settings
      @logger = logger
      @server_dirs = server_dirs
    end

    # The newest first.
    def all
      folders.filter_map { |folder| kept(folder) }.sort_by { |file, time| [-time.to_f, file.name] }.map(&:first)
    end

    def find(folder) = all.find { |file| file.folder == folder }

    # device: its name, as the user sees it.
    def delivered(path, device)
      mark = File.join(File.dirname(path), MARK)
      names = File.exist?(mark) ? lines(mark) : []
      File.write(mark, [*names, device].uniq.join("\n")) # also sets the time
    rescue Errno::ENOENT
      nil # deleted while it was sent
    end

    def delete(folder)
      FileUtils.rm_rf(File.join(@dir, folder)) if folder.match?(FOLDER)
    end

    # Deletes what is too old. Only call it while no download runs.
    # in_use: paths that a waiting job still needs.
    def sweep(in_use: [])
      folders.each do |folder|
        file, = kept(folder)
        next if file && (in_use.include?(file.path) || Time.now < file.until)

        delete(folder)
        @logger.info("Deleted the old file in #{folder}")
      end
      unfinished.each { |folder| FileUtils.rm_rf(File.join(@dir, folder)) }
      sweep_server
    end

    private

    def folders = Dir.children(@dir).grep(FOLDER)

    # A web download that was stopped by a restart.
    def unfinished = Dir.children(@dir).grep(/\A\.\h{8}\z/)

    # Returns the file and the time from which its hours count, or nil for an empty folder.
    def kept(folder)
      dir = File.join(@dir, folder)
      name = Dir.children(dir).find { |child| child != MARK } or return
      path = File.join(dir, name)
      mark = File.join(dir, MARK)
      delivered = File.exist?(mark)
      time = File.mtime(delivered ? mark : dir)
      [Kept.new(path: path, name: name, size: File.size(path), delivered: delivered,
                devices: delivered ? lines(mark) : [], until: time + keep_time(delivered ? :delivered : :failed)), time]
    rescue Errno::ENOENT
      nil # just deleted
    end

    def lines(mark) = File.read(mark, encoding: "UTF-8").split("\n")

    def keep_time(kind) = @settings.keep_hours(kind) * 3600

    # The server goes on with a download when the bot was stopped or gave up, and keeps the
    # file. Nobody will ask for it any more. The paths contain the bot token, so never log them.
    def sweep_server
      return unless @server_dirs

      Dir.glob(File.join(@server_dirs, "*")).each do |path|
        stat = File.lstat(path)
        File.delete(path) if stat.file? && Time.now - [stat.mtime, stat.ctime].max >= keep_time(:failed)
      rescue Errno::ENOENT
        nil
      end
    end
  end
end
