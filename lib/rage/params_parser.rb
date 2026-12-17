# frozen_string_literal: true

class Rage::ParamsParser
  def self.prepare(env, url_params)
    has_body, query_string, content_type = env["IODINE_HAS_BODY"], env["QUERY_STRING"], env["CONTENT_TYPE"]

    query_params = Iodine::Rack::Utils.parse_nested_query(query_string) if query_string != ""
    unless has_body
      if query_params
        return query_params.merge!(url_params)
      else
        return url_params
      end
    end

    request_params = if content_type&.start_with?("application/json")
      parse_json(env["rack.input"])
    elsif content_type&.start_with?("application/x-www-form-urlencoded") || content_type.nil?
      parse_urlencoded(env["rack.input"])
    elsif content_type&.start_with?("multipart/form-data")
      parse_multipart(env["rack.input"], content_type)
    end

    if request_params && !query_params
      request_params.merge!(url_params)
    elsif request_params && query_params
      request_params.merge!(query_params, url_params)
    elsif query_params
      query_params.merge!(url_params)
    else
      url_params
    end

  rescue
    raise Rage::Errors::BadRequest
  end

  def self.parse_json(input)
    input.rewind
    json_parse(input.read)
  end

  def self.parse_urlencoded(input)
    input.rewind
    Iodine::Rack::Utils.parse_urlencoded_nested_query(input.read)
  end

  def self.parse_multipart(input, content_type)
    Iodine::Rack::Utils.parse_multipart(input, content_type)
  end

  if defined?(::FastJsonparser)
    def self.json_parse(json)
      FastJsonparser.parse(json, symbolize_keys: true)
    end
  else
    def self.json_parse(json)
      JSON.parse(json, symbolize_names: true)
    end
  end
end
