module OkuriPetti
  module Text
    # Every message about one file looks the same. The name has its own line, and an
    # instruction comes only after an empty line:
    #
    #   ⬇️ Downloading 42.00%: 1.9 GB / 4.5 GB · 12 MB/s
    #   movie.mkv
    #
    #   Where should it go?
    def self.file(head, name, note = nil) = ["#{head}\n#{name}", note].compact.join("\n\n")
  end
end
