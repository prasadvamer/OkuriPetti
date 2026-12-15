module OkuriPetti
  # The file inside a Telegram message.
  IncomingFile = Data.define(:id, :name, :size, :key) do
    # key: the same for the same file, also when it is sent again. The id can change.
    def initialize(id:, name:, size:, key: id) = super

    # Returns nil when the message has no file.
    def self.from_message(message)
      # An animation also comes as a document, with the same file.
      kind = %i[document video audio voice video_note].find { |name| message.public_send(name) }
      media = kind ? message.public_send(kind) : message.photo&.last # the last photo is the largest
      return unless media

      name = media.file_name if media.respond_to?(:file_name)
      name = fallback_name(kind || :photo, media) if name.to_s.strip.empty?
      new(id: media.file_id, name: safe_name(name), size: media.file_size, key: media.file_unique_id)
    end

    def self.fallback_name(kind, media)
      extension = { video: "mp4", video_note: "mp4", audio: "mp3", voice: "ogg", photo: "jpg" }.fetch(kind, "bin")
      "#{kind}_#{media.file_unique_id}.#{extension}"
    end

    # The sender chooses the name, so it must not be able to leave the staging folder.
    def self.safe_name(name)
      clean = name.scrub("_").gsub(%r{[/\\[:cntrl:]]}, "_").strip.sub(/\A[.-]+/, "_")
      clean = "file" if clean.empty?
      return clean if clean.bytesize <= 200 # Linux allows 255 bytes

      extension = File.extname(clean)
      extension = "" if extension.bytesize > 20
      clean.delete_suffix(extension).byteslice(0, 200 - extension.bytesize).scrub("") + extension
    end
  end
end
