# WhatsApp Cloud API accepts videos only as MP4 (H.264 + AAC) up to 16 MB.
# Re-encodes the attachment in place so it fits, keeping as much quality as the
# size budget allows. Returns true when the attachment is ready to send as a
# video, false when the video is too long to fit without visible quality loss
# (the caller then sends the original file as a document instead).
class Whatsapp::VideoCompressorService
  MAX_BYTES = 15.5.megabytes # headroom under WhatsApp's 16 MB cap
  AUDIO_KBPS = 128
  MIN_VIDEO_KBPS = 500 # below this the picture gets visibly blocky
  MAX_VIDEO_KBPS = 5000

  pattr_initialize [:attachment!]

  def perform
    attachment.file.open do |source|
      info = probe(source.path)
      return true if ready_as_is?(info)
      return remux(source.path) if codecs_ok?(info) && info[:size] <= MAX_BYTES

      video_kbps = video_budget_kbps(info)
      return false if video_kbps < MIN_VIDEO_KBPS

      compress(source.path, info, video_kbps)
    end
  end

  private

  def probe(path)
    out, = Open3.capture3('ffprobe', '-v', 'error', '-show_entries', 'format=duration,size,format_name:stream=codec_type,codec_name',
                          '-of', 'json', path)
    json = JSON.parse(out)
    streams = json['streams'] || []
    {
      duration: json.dig('format', 'duration').to_f,
      size: json.dig('format', 'size').to_i,
      video_codec: streams.find { |s| s['codec_type'] == 'video' }&.dig('codec_name'),
      audio_codec: streams.find { |s| s['codec_type'] == 'audio' }&.dig('codec_name'),
      audio: streams.any? { |s| s['codec_type'] == 'audio' }
    }
  end

  # ffprobe reports MOV as "mov,mp4,...", so the stored content type decides: WhatsApp rejects video/quicktime.
  def ready_as_is?(info)
    info[:size] <= MAX_BYTES && attachment.file.content_type == 'video/mp4' && codecs_ok?(info)
  end

  def codecs_ok?(info)
    info[:video_codec] == 'h264' && (!info[:audio] || info[:audio_codec] == 'aac')
  end

  # Same streams in an MP4 container: no re-encode, no quality loss.
  def remux(source_path)
    Tempfile.create(['whatsapp_video', '.mp4']) do |output|
      _out, err, status = Open3.capture3('ffmpeg', '-y', '-v', 'error', '-i', source_path, '-map', '0:v:0', '-map', '0:a:0?',
                                         '-c', 'copy', '-movflags', '+faststart', output.path)
      Rails.logger.error("WhatsApp video remux failed: #{err}") unless status.success?
      return false unless status.success?

      replace_file(output.path)
      true
    end
  end

  def video_budget_kbps(info)
    return MAX_VIDEO_KBPS if info[:duration] <= 0

    total_kbps = (MAX_BYTES * 8 / 1000.0) / info[:duration]
    [(total_kbps * 0.95) - (info[:audio] ? AUDIO_KBPS : 0), MAX_VIDEO_KBPS].min.floor
  end

  # Short side by bitrate: keep 1080p when the budget allows it, otherwise step
  # down so fewer pixels share the bits and the picture stays sharp.
  def short_side_for(video_kbps)
    return 1080 if video_kbps >= 3500
    return 720 if video_kbps >= 1500

    480
  end

  def compress(source_path, info, video_kbps)
    Tempfile.create(['whatsapp_video', '.mp4']) do |output|
      [video_kbps, (video_kbps * 0.85).floor].each do |kbps|
        transcode(source_path, output.path, kbps, info[:audio])
        next if File.size(output.path) > MAX_BYTES

        replace_file(output.path)
        return true
      end
      false
    end
  end

  def transcode(source_path, output_path, kbps, audio)
    side = short_side_for(kbps)
    scale = "scale=w='if(lte(iw,ih),min(iw,#{side}),-2)':h='if(lte(iw,ih),-2,min(ih,#{side}))'"
    command = ['ffmpeg', '-y', '-v', 'error', '-i', source_path, '-vf', scale,
               '-c:v', 'libx264', '-preset', 'medium', '-profile:v', 'main', '-pix_fmt', 'yuv420p',
               '-crf', '21', '-maxrate', "#{kbps}k", '-bufsize', "#{kbps * 2}k"]
    command += audio ? ['-c:a', 'aac', '-b:a', "#{AUDIO_KBPS}k", '-ac', '2'] : ['-an']
    command += ['-movflags', '+faststart', output_path]
    _out, err, status = Open3.capture3(*command)
    Rails.logger.error("WhatsApp video compression failed: #{err}") unless status.success?
  end

  def replace_file(path)
    filename = "#{File.basename(attachment.file.filename.to_s, '.*')}.mp4"
    attachment.file.attach(io: File.open(path), filename: filename, content_type: 'video/mp4')
  end
end
