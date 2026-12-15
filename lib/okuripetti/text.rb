module OkuriPetti
  module Text
    # Every message about one file looks the same. The name has its own line, and an
    # instruction comes only after an empty line:
    #
    #   📤 Sending 42.00%:
    #   movie.mkv
    #
    #   18 MB of 4.5 GB
    def self.file(head, name, note = nil) = ["#{head}\n#{name}", note].compact.join("\n\n")
  end
end
