require_relative "test_helper"
require_relative "../lib/okuripetti/storage"

class StorageTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @staging = File.join(@dir, "staging")
    FileUtils.mkdir_p(@staging)
    @storage = OkuriPetti::Storage.new(@staging, settings: NoWaiting, logger: SILENT, server_dirs: File.join(@dir, "1:secret", "*"))
  end

  def teardown = FileUtils.rm_rf(@dir)

  def add(folder, hours:, delivered: false)
    dir = File.join(@staging, folder)
    FileUtils.mkdir_p(dir)
    path = File.join(dir, "#{folder}.bin")
    File.write(path, "x")
    @storage.delivered(path, "TV") if delivered
    FileUtils.touch([dir, *(File.join(dir, ".delivered") if delivered)], mtime: Time.now - hours * 3600)
    path
  end

  def names = @storage.all.map(&:folder)

  def keep_hours(_kind) = @hours # stands in for Settings

  def test_sweep
    add("aaaaaaa1", hours: 23)
    add("aaaaaaa2", hours: 25)
    add("aaaaaaa3", hours: 5, delivered: true)
    add("aaaaaaa4", hours: 7, delivered: true)
    waiting = add("aaaaaaa5", hours: 30)
    FileUtils.mkdir_p(File.join(@staging, ".aaaaaaa6"))
    FileUtils.mkdir_p(File.join(@staging, "other"))
    @storage.sweep(in_use: [waiting])
    assert_equal %w[aaaaaaa3 aaaaaaa1 aaaaaaa5], names
    assert_equal %w[aaaaaaa1 aaaaaaa3 aaaaaaa5 other], Dir.children(@staging).sort
  end

  def test_leftovers_of_the_server
    root = File.join(@dir, "1:secret")
    FileUtils.mkdir_p(File.join(root, "documents"))
    [File.join(root, "td.binlog"), File.join(root, "documents", "new")].each { |path| File.write(path, "x") }
    @storage.sweep
    assert_equal %w[documents/new td.binlog], Dir.glob("**/*", base: root).reject { |name| name == "documents" }.sort
    @hours = 0
    OkuriPetti::Storage.new(@staging, settings: self, logger: SILENT, server_dirs: File.join(root, "*")).sweep
    assert_equal %w[documents td.binlog], Dir.glob("**/*", base: root).sort
  end

  def test_a_file_that_was_deleted_while_it_was_sent
    path = add("aaaaaaa1", hours: 0)
    @storage.delete("aaaaaaa1")
    @storage.delivered(path, "TV")
    assert_empty names
  end

  def test_the_devices_that_have_the_file
    path = add("aaaaaaa1", hours: 0)
    assert_equal [false, []], @storage.all.first.then { |file| [file.delivered, file.devices] }
    ["Anu's 💻 Laptop", "TV", "Anu's 💻 Laptop"].each { |name| @storage.delivered(path, name) }
    assert_equal [true, ["Anu's 💻 Laptop", "TV"]], @storage.all.first.then { |file| [file.delivered, file.devices] }
    File.write(File.join(File.dirname(path), ".delivered"), "") # from an older version
    assert_equal [true, []], @storage.all.first.then { |file| [file.delivered, file.devices] }
  end

  def test_another_delivery_keeps_the_file_longer
    path = add("aaaaaaa1", hours: 7, delivered: true)
    @storage.delivered(path, "TV")
    @storage.sweep
    assert_equal %w[aaaaaaa1], names
  end
end
