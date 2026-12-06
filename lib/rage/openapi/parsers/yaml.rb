# frozen_string_literal: true

class Rage::OpenAPI::Parsers::YAML
  # @private
  class OptionalParam < String
  end

  def initialize(namespace: Object, **)
    @namespace = namespace
  end

  def known_definition?(yaml)
    object = process_yaml(yaml) rescue nil
    !!object && object.is_a?(Enumerable)
  end

  def parse(yaml)
    __parse(process_yaml(yaml))
  end

  private

  def __parse(object)
    spec = {}

    if object.is_a?(Hash)
      spec = { "type" => "object", "properties" => {} }

      object.each do |key, value|
        key = OptionalParam.new(key[0...-1]) if key.end_with?("?")

        spec["properties"][key] = if value.is_a?(Enumerable)
          __parse(value)
        else
          type_to_spec(value)
        end
      end

      spec["required"] = spec["properties"].keys.select { |k| !k.is_a?(OptionalParam) }

    elsif object.is_a?(Array) && object.length == 1
      spec = { "type" => "array", "items" => object[0].is_a?(Enumerable) ? __parse(object[0]) : type_to_spec(object[0]) }

    elsif object.is_a?(Array)
      spec = { "type" => "string", "enum" => object }
    end

    spec
  end

  def type_to_spec(type)
    is_collection, type_str = if type.is_a?(String)
      Rage::OpenAPI.__try_parse_collection(type)
    else
      [false, type]
    end

    spec = constant_enum_spec(type_str) || Rage::OpenAPI.__type_to_spec(type_str) || { "type" => "string", "enum" => [type_str] }

    if is_collection
      { "type" => "array", "items" => spec }
    else
      spec
    end
  end

  def constant_enum_spec(type)
    return unless type.is_a?(String)
    return unless type.match?(/\A[A-Z][A-Za-z0-9_]*(::[A-Z][A-Za-z0-9_]*)*\z/)

    constant = @namespace.const_get(type)
    return if constant.is_a?(Module)

    values = case constant
    when Array
      constant
    when Hash
      constant.keys
    else
      constant.to_a if defined?(Set) && constant.is_a?(Set)
    end
    return if values.nil?

    values = values.map { |value| value.is_a?(Symbol) ? value.to_s : value }
    types = values.map do |value|
      if value.is_a?(String)
        "string"
      elsif value.is_a?(Integer)
        "integer"
      elsif value.is_a?(TrueClass) || value.is_a?(FalseClass)
        "boolean"
      elsif value.is_a?(Float)
        "number"
      end
    end.uniq

    spec = if types.length == 1
      case types.first
      when "string" then { "type" => "string" }
      when "integer" then { "type" => "integer" }
      when "boolean" then { "type" => "boolean" }
      when "number" then { "type" => "number", "format" => "float" }
      else {}
      end
    else
      {}
    end
    spec["enum"] = values
    spec
  rescue NameError
    Rage::OpenAPI.__log_warn("could not resolve OpenAPI constant: #{type}") if type.include?("::")
    nil
  end

  def process_yaml(str)
    YAML.safe_load(str.gsub(/Array<([^>]+)>/, '[\1]'))
  end
end
