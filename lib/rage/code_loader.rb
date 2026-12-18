# frozen_string_literal: true

require "zeitwerk"

class Rage::CodeLoader
  BACKGROUND_RELOAD_INTERVAL = 1_000
  private_constant :BACKGROUND_RELOAD_INTERVAL

  # @private
  Watch = Struct.new(:paths, :snapshot, :callback)

  def initialize
    @reloading = false
    @autoload_path = Rage.root.join("app")
    @watches = {}
  end

  def setup
    @loader = Zeitwerk::Loader.new

    enable_reloading = Rage.env.development?
    enable_eager_loading = !Rage.env.development? && !Rage.env.test?

    @loader.push_dir(@autoload_path.to_s)
    # The first level of directories in app directory won't be treated as modules
    # e.g. app/controllers/pages_controller.rb will be linked to PagesController class
    # instead of Controllers::PagesController
    @loader.collapse("#{Rage.root}/app/*")
    @loader.enable_reloading if enable_reloading
    @reloading_enabled = enable_reloading
    @loader.setup
    @loader.eager_load if enable_eager_loading

    configure_components
  end

  # in standalone mode - reload the code and the routes
  def reload
    return unless @loader

    @reloading = true
    @reload_in_progress = true
    @loader.reload

    Rage.__router.reset_routes
    load("#{Rage.root}/config/routes.rb")

    reload_components
    Rage.config.run_hooks_for(:after_reload)
    run_watch_callbacks
  ensure
    @reload_in_progress = false
  end

  # @private
  # Development only. Watch the files and call the block after a reload in which any of them changed.
  # The files are also checked in the background, so that changes are picked up even if the server receives no requests.
  # Registering a watch with an existing ID replaces the previous one.
  #
  # @param id [Object] the watch ID
  # @param paths [Array<String>] the files to watch
  # @yieldparam changed_paths [Array<String>] the changed files; deleted files are included
  def watch_for_reload(id:, paths:, &callback)
    return unless @loader

    @watches[id] = Watch.new(paths, snapshot(paths), callback)
    start_background_reload if @reloading_enabled
  end

  # @private
  # Whether the constant is managed by the code loader and will be reloaded.
  # @return [Boolean, nil] `nil` if the code loader is not set up (e.g. in Rails mode)
  def reloadable?(cpath)
    @loader&.unloadable_cpath?(cpath)
  end

  # in Rails mode - reset the routes; everything else will be done by Rails
  def rails_mode_reload
    return if @loader

    @reloading = true
    Rage.__router.reset_routes

    reload_components
    Rage.config.run_hooks_for(:after_reload)
  end

  def reloading?
    @reloading
  end

  def check_updated!
    current_watched = @autoload_path.glob("**/*.{rb,erb}") + Rage.root.glob("config/routes.rb") + Rage.root.glob("config/openapi_components.*")
    current_watched += Rage.config.code_loader.reload_paths.flat_map { |pattern| Rage.root.glob(pattern) }

    current_update_at = current_watched.max_by { |path| path.exist? ? path.mtime.to_f : 0 }&.mtime.to_f
    return false if !@last_watched && !@last_update_at

    current_watched.size != @last_watched.size || current_update_at != @last_update_at

  ensure
    @last_watched, @last_update_at = current_watched, current_update_at
  end

  def load_file(path)
    @loader.load_file(path)
  end

  private

  def snapshot(paths)
    paths.to_h { |path| [path, File.exist?(path) ? File.mtime(path) : nil] }
  end

  def watches_changed?
    @watches.each_value.any? { |watch| snapshot(watch.paths) != watch.snapshot }
  end

  # call the callbacks of the watches whose files changed
  def run_watch_callbacks
    # a callback can replace its own watch, e.g. when a daemon restarts with the reloaded class
    @watches.values.each do |watch|
      current = snapshot(watch.paths)
      next if current == watch.snapshot

      changed_paths = current.filter_map { |path, mtime| path if mtime != watch.snapshot[path] }
      # update the snapshot first, so that a failed callback is retried only when the files change again
      watch.snapshot = current
      watch.callback.call(changed_paths)
    rescue => e
      Rage.logger.error("Reload callback failed with exception: #{e.class} (#{e.message}):\n#{e.backtrace.join("\n")}")
      Rage::Errors.report(e)
    end
  end

  # If a background reload fails, the request-time change tracking is left as is,
  # so that the next request retries the reload and renders the error.
  def start_background_reload
    return if @background_reload_started
    @background_reload_started = true

    Iodine.run_every(BACKGROUND_RELOAD_INTERVAL) do
      next if @reload_in_progress || !watches_changed?

      # don't retry a failed reload until the files change again
      watched_state = @watches.transform_values { |watch| snapshot(watch.paths) }
      next if watched_state == @failed_watched_state

      begin
        reload
        @failed_watched_state = nil
        # the whole application has been reloaded - sync the request-time change tracking
        check_updated!
      rescue ScriptError, StandardError => e
        @failed_watched_state = watched_state
        Rage.logger.error("Failed to reload code: #{e.class} (#{e.message})")
      end
    end
  end

  def configure_components
    if Rage.env.development? && (Rage.config.deferred.configured? || Rage.config.deferred.has_default_disk_storage?)
      # if there's at least one task, `Rage::Deferred` will be automatically loaded in production;
      # in development, however, eager loading is disabled, and we want to automatically load
      # the module in case it was explicitly configured or if a disk storage exists
      Rage::Deferred
    end
  end

  def reload_components
    unless Rage.autoload?(:Cable) # the `Cable` component is loaded
      ObjectSpace.each_object(Rage::Cable::Router).each(&:reset)
    end

    unless Rage.autoload?(:OpenAPI) # the `OpenAPI` component is loaded
      Rage::OpenAPI.__reset_data_cache
    end

    unless Rage.autoload?(:Events) # the `Events` component is loaded
      Rage::Events.__reset_subscribers
    end
  end
end
