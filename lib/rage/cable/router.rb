# frozen_string_literal: true

class Rage::Cable::Router
  # @private
  # @param protocol [Rage::Cable::Protocols::Base]
  # @param namespace [Module]
  # @param namespace_registry [Rage::Cable::NamespaceRegistry]
  def initialize(protocol, namespace, namespace_registry = Rage::Cable.__namespace_registry)
    # Hash<String(channel name) => Proc(new channel instance)>
    @channels_map = {}
    @protocol = protocol
    @namespace = namespace
    @namespace_registry = namespace_registry
    init_connection_class
  end

  # Calls the `connect` method on the `Connection` class to handle authentication.
  #
  # @param connection [Rage::Cable::WebSocketConnection] the connection object
  # @param env [Hash] the Rack environment
  # @return [true] if the connection was accepted
  # @return [false] if the connection was rejected
  def process_connection(connection, env)
    cable_connection = @connection_class.new(env)
    cable_connection.__connect(connection, @protocol)

    if cable_connection.rejected?
      Rage.logger.debug { "An unauthorized connection attempt was rejected" }
    else
      env["rage.identified_by"] = cable_connection.__identified_by_map
      env["rage.cable"] = {}
    end

    !cable_connection.rejected?
  end

  # Calls the `subscribed` method on the specified channel.
  #
  # @param connection [Rage::Cable::WebSocketConnection] the connection object
  # @param env [Hash] the Rack environment
  # @param identifier [String] the identifier of the subscription
  # @param channel_name [String] the name of the channel class
  # @param params [Hash] the params hash associated with the subscription
  #
  # @return [:invalid] if the subscription class does not exist
  # @return [:rejected] if the subscription was rejected
  # @return [:subscribed] if the subscription was accepted
  def process_subscription(connection, env, identifier, channel_name, params)
    channel_class = @channels_map[channel_name] || begin
      klass = resolve_channel_class(channel_name)

      if klass.nil?
        Rage.logger.debug { "Subscription class not found: #{channel_name}" }
        return :invalid
      end

      klass.__register_actions(@protocol).tap do |available_actions|
        Rage.logger.debug { "Compiled #{klass.name}. Available remote actions: #{available_actions}." }
      end

      @channels_map[channel_name] = klass
    end

    channel = channel_class.new(connection, params, env["rage.identified_by"])
    channel.__run_action(:subscribed)

    if channel.subscription_rejected?
      Rage.logger.debug { "#{channel_class} is transmitting the subscription rejection" }
      # if the subscription is rejected in the `subscribed` method, ActionCable will additionally run
      # the `unsubscribed` method; this makes little sense to me as the client was never subscribed in
      # the first place; additionally, I don't think this behaviour is documented anywhere;
      # so, I'm going to leave this line commented out for now;
      # channel.__run_action(:unsubscribed)
      :rejected
    else
      Rage.logger.debug { "#{channel_class} is transmitting the subscription confirmation" }
      env["rage.cable"][identifier] = channel
      :subscribed
    end
  end

  # Calls the handler method on the specified channel.
  #
  # @param env [Hash] the Rack environment
  # @param identifier [String] the identifier of the subscription
  # @param action_name [Symbol] the name of the handler method
  # @param data [Object] the data sent by the client
  #
  # @return [:no_subscription] if the client is not subscribed to the specified channel
  # @return [:unknown_action] if the action does not exist on the specified channel
  # @return [:processed] if the message has been successfully processed
  def process_message(_, env, identifier, action_name, data)
    channel = env["rage.cable"][identifier]
    unless channel
      Rage.logger.debug { "Unable to find the subscription" }
      return :no_subscription
    end

    if channel.__has_action?(action_name)
      channel.__run_action(action_name, data)
      :processed
    else
      Rage.logger.debug { "Unable to process #{channel.class.name}##{action_name}" }
      :unknown_action
    end
  end

  # Runs the `unsubscribed` method on a specific channel without closing the connection.
  #
  # @param env [Hash] the Rack environment
  # @param identifier [String] the identifier of the subscription
  def process_unsubscription(_, env, identifier)
    channel = env["rage.cable"].delete(identifier)
    unless channel
      Rage.logger.debug { "Unable to find the subscription" }
      return
    end

    channel.__run_action(:unsubscribed)
  end

  # Runs the `unsubscribed` methods on all the channels the client is subscribed to.
  #
  # @param connection [Rage::Cable::WebSocketConnection] the connection object
  # @param env [Hash] the Rack environment
  def process_disconnection(connection, env)
    env["rage.cable"]&.each do |_, channel|
      channel.__run_action(:unsubscribed)
    end

    cable_connection = @connection_class.new(env, env["rage.identified_by"])
    cable_connection.__disconnect(connection)
  end

  # @private
  def reset
    if @namespace.name
      old_namespace = @namespace
      @namespace = Object.const_get(@namespace.name)
      @namespace_registry.replace(old_namespace, @namespace) unless @namespace.equal?(old_namespace)
    end

    @channels_map.clear
    init_connection_class
  end

  private

  def resolve_channel_class(channel_name)
    return nil unless channel_name.is_a?(String) && !channel_name.empty?

    current = @namespace
    channel_name.split("::", -1).each do |segment|
      return nil if segment.empty? || !current.is_a?(Module)
      return nil unless current.const_defined?(segment, false)

      current = current.const_get(segment, false)
      return nil if current.equal?(Object) || current.equal?(BasicObject)
      return nil if current.is_a?(Module) && @namespace_registry.isolated_namespace?(current, @namespace)
    end

    return nil if current.equal?(Rage::Cable::Channel) || !current.respond_to?(:ancestors) || !current.ancestors.include?(Rage::Cable::Channel)
    return nil unless @namespace_registry.owned_by?(current, @namespace)

    current
  rescue NameError
    nil
  end

  def init_connection_class
    @connection_class = if @namespace.const_defined?("RageCable::Connection", false)
      @namespace.const_get("RageCable::Connection", false)
    elsif @namespace.const_defined?("ApplicationCable::Connection", false)
      @namespace.const_get("ApplicationCable::Connection", false)
    else
      puts "WARNING: Could not find the RageCable connection class! All connections will be accepted by default."
      Rage::Cable::Connection
    end
  end
end
