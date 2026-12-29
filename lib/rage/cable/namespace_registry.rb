# frozen_string_literal: true

# @private
class Rage::Cable::NamespaceRegistry
  def initialize
    @namespaces = {}
  end

  def register(namespace, protocol)
    existing_namespace, existing_protocol = find_entry(namespace)
    if existing_namespace
      if existing_protocol != protocol
        raise ArgumentError, "Namespace #{namespace} is already registered with a different protocol."
      end

      @namespaces.delete(existing_namespace) unless existing_namespace.equal?(namespace)
    end

    @namespaces[namespace] = protocol
  end

  def isolated_namespace?(mod, current_namespace)
    !mod.equal?(Object) && !mod.equal?(current_namespace) && @namespaces.key?(mod)
  end

  def owned_by?(channel_class, namespace)
    channel_name = channel_class.name
    return false unless channel_name

    best_namespace = Object
    best_length = 0

    @namespaces.each_key do |ns|
      next if ns.equal?(Object)

      ns_name = ns.name || ns.to_s
      if channel_name.start_with?("#{ns_name}::") && ns_name.length > best_length
        best_namespace = ns
        best_length = ns_name.length
      end
    end

    unless namespace.equal?(Object) || @namespaces.key?(namespace)
      ns_name = namespace.name || namespace.to_s
      if channel_name.start_with?("#{ns_name}::") && ns_name.length > best_length
        best_namespace = namespace
      end
    end

    best_namespace.equal?(namespace)
  end

  def replace(old_namespace, new_namespace)
    return unless @namespaces.key?(old_namespace)

    @namespaces[new_namespace] = @namespaces.delete(old_namespace)
  end

  def reset
    @namespaces.clear
  end

  private

  def find_entry(namespace)
    return [namespace, @namespaces[namespace]] if @namespaces.key?(namespace)

    namespace_name = namespace.name
    return nil unless namespace_name

    @namespaces.find { |ns, _| ns.name == namespace_name }
  end
end
