class Whatsapp::TemplateProcessorService
  pattr_initialize [:channel!, :template_params, :message]

  def call
    return [nil, nil, nil, nil] if template_params.blank?

    process_template_with_params
  end

  private

  def process_template_with_params
    [
      template_params['name'],
      template_params['namespace'],
      template_params['language'],
      processed_templates_params
    ]
  end

  def find_template
    channel.message_templates.find do |t|
      t['name'] == template_params['name'] &&
        t['language']&.downcase == template_params['language']&.downcase &&
        t['status']&.downcase == 'approved'
    end
  end

  def processed_templates_params
    template = find_template
    return if template.blank?

    # Convert legacy format to enhanced format before processing
    converter = Whatsapp::TemplateParameterConverterService.new(template_params, template)
    normalized_params = converter.normalize_to_enhanced

    process_enhanced_template_params(template, normalized_params['processed_params'])
  end

  def process_enhanced_template_params(template, processed_params = nil)
    processed_params ||= template_params['processed_params']
    components = []

    components.concat(process_header_components(processed_params, template))
    components.concat(process_body_components(processed_params, template))
    components.concat(process_footer_components(processed_params))
    components.concat(process_button_components(processed_params))

    @template_params = components
  end

  def process_header_components(processed_params, template)
    header_data = processed_params['header'].presence || example_media_header(template)
    return [] if header_data.blank?

    header_params = build_header_params(header_data)
    header_params.present? ? [{ type: 'header', parameters: header_params }] : []
  end

  def build_header_params(header_data)
    return [{ type: header_data['media_type'], header_data['media_type'] => { id: header_data['media_id'] } }] if header_data['media_id']

    header_params = []
    header_data.each do |key, value|
      next if value.blank?

      if media_url_with_type?(key, header_data)
        media_name = header_data['media_name']
        media_param = parameter_builder.build_media_parameter(value, header_data['media_type'], media_name)
        header_params << media_param if media_param
      elsif key != 'media_type' && key != 'media_name'
        header_params << parameter_builder.build_parameter(value)
      end
    end
    header_params
  end

  # A media header (image/video/document) must always carry its media. When the sender
  # didn't pick one, reuse the sample stored with the approved template. Meta won't
  # fetch its own sample link (403), so we download it and upload it as WhatsApp media.
  def example_media_header(template)
    header = template['components']&.find { |c| c['type'] == 'HEADER' }
    return if header.blank? || %w[IMAGE VIDEO DOCUMENT].exclude?(header['format'])

    url = header.dig('example', 'header_handle', 0)
    media_id = url.present? && channel.provider == 'whatsapp_cloud' && uploaded_media_id(url)
    return unless media_id

    show_media_in_chat(url, header['format'].downcase)
    { 'media_id' => media_id, 'media_type' => header['format'].downcase }
  end

  # The template goes out with its media, so show that media on the message in the chat too.
  def show_media_in_chat(url, media_type)
    return if message.blank? || message.attachments.exists?

    message.attachments.create!(account_id: message.account_id, file_type: media_type == 'document' ? :file : media_type,
                                file: { io: Down.download(url), filename: File.basename(URI(url).path) })
  rescue StandardError => e
    Rails.logger.error("WhatsApp template media preview failed: #{e.message}")
  end

  def uploaded_media_id(url)
    cache_key = "whatsapp_template_media/#{channel.id}/#{Digest::SHA1.hexdigest(URI(url).path)}"
    Rails.cache.fetch(cache_key, expires_in: 20.days, skip_nil: true) { upload_media(url) }
  end

  # HTTParty's multipart body is rejected by the media endpoint ("file is required"); Net::HTTP's form works.
  def upload_media(url)
    ext = File.extname(URI(url).path)
    path = Rails.root.join('tmp', "whatsapp_template_media_#{SecureRandom.hex(6)}#{ext}").to_s
    Down.download(url, destination: path)
    uri = URI("#{ENV.fetch('WHATSAPP_CLOUD_BASE_URL', 'https://graph.facebook.com')}/v13.0/#{channel.provider_config['phone_number_id']}/media")
    response = post_media(uri, path, Rack::Mime.mime_type(ext))
    Rails.logger.error("WhatsApp template media upload failed: #{response.body}") unless response.is_a?(Net::HTTPSuccess)
    JSON.parse(response.body)['id']
  ensure
    FileUtils.rm_f(path) if path
  end

  def post_media(uri, path, mime)
    File.open(path) do |file|
      request = Net::HTTP::Post.new(uri)
      request['Authorization'] = "Bearer #{channel.provider_config['api_key']}"
      request.set_form([['messaging_product', 'whatsapp'], ['type', mime],
                        ['file', file, { filename: File.basename(path), content_type: mime }]], 'multipart/form-data')
      Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https') { |http| http.request(request) }
    end
  end

  def media_url_with_type?(key, header_data)
    key == 'media_url' && header_data['media_type'].present?
  end

  def process_body_components(processed_params, template)
    return [] if processed_params['body'].blank?

    body_params = processed_params['body'].filter_map do |key, value|
      next if value.blank?

      parameter_format = template['parameter_format']
      if parameter_format == 'NAMED'
        parameter_builder.build_named_parameter(key, value)
      else
        parameter_builder.build_parameter(value)
      end
    end

    body_params.present? ? [{ type: 'body', parameters: body_params }] : []
  end

  def process_footer_components(processed_params)
    return [] if processed_params['footer'].blank?

    footer_params = processed_params['footer'].filter_map do |_, value|
      next if value.blank?

      parameter_builder.build_parameter(value)
    end

    footer_params.present? ? [{ type: 'footer', parameters: footer_params }] : []
  end

  def process_button_components(processed_params)
    return [] if processed_params['buttons'].blank?

    button_params = processed_params['buttons'].filter_map.with_index do |button, index|
      next if button.blank?

      if button['type'] == 'url' || button['parameter'].present?
        {
          type: 'button',
          sub_type: button['type'] || 'url',
          index: index,
          parameters: [parameter_builder.build_button_parameter(button)]
        }
      end
    end

    button_params.compact
  end

  def parameter_builder
    @parameter_builder ||= Whatsapp::PopulateTemplateParametersService.new
  end
end
