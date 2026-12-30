module Garnet::Audio::Scene
  # Marks an entity whose world transform is an audio listener.
  #
  # The listener sits at the entity's origin, faces along its local forward
  # axis and hears its local positive X axis in the right speaker. Several
  # listeners (split screen, for example) mix by the loudest level.
  struct Listener < Garnet::Component
    def initialize
    end
  end

  # A one-shot sound request, handled by `Plugin` in the `Audio` phase.
  #
  # ```
  # world.emit(Garnet::Audio::Scene::Cue.new(thud, at: crate, gain: 0.8))
  # world.emit(Garnet::Audio::Scene::Cue.new(click)) # not positioned
  # world.emit(Garnet::Audio::Scene::Cue.new(echo, at: wall, delay: 0.3.seconds, voice_limit: 64))
  # ```
  #
  # With *at* an entity, the sound is placed at that entity's world position
  # when the cue is handled; with a `Position` or `Math::Vec3`, at that
  # point. Placed cues use the selected falloff (squared by default) over *range*
  # scene units and are skipped when inaudible or when no voice is free.
  # Unplaced cues play centered at *gain*.
  #
  # *delay* (seconds or a `Time::Span`) starts the sound that much later on
  # the mixer clock. *voice_limit* skips the cue while that many voices or
  # more are already playing, which keeps ambient layers from starving
  # important sounds. With `Audio::Output`, the limit applies to placed cues.
  #
  # *channel* picks the `Audio::Channel` with `Audio::Output` (effects by
  # default); *bus* picks a `Bus` with a world-thread `Mixer` (master by
  # default). Each is ignored by the other mode.
  struct Cue
    getter sound : Sound
    # Entity whose position places the sound, if any.
    getter entity : Garnet::Entity?
    # Explicit position, if any.
    getter position : Position?
    getter gain : Float32
    getter pitch : Float32
    getter range : Float64
    getter falloff : Falloff
    # Seconds to wait before the sound starts.
    getter delay : Float64
    # Voices playing at or above which the cue is skipped, if any.
    getter voice_limit : Int32?
    # Bus to play on, or the mixer's master bus (world-thread mixer only).
    getter bus : Bus?
    # Channel to play on with `Audio::Output`, or effects.
    getter channel : Channel?

    def initialize(@sound : Sound, *, at : Garnet::Entity | Position | Garnet::Math::Vec3 | Nil = nil, gain : Number = 1_f32,
                   pitch : Number = 1_f32, range : Number = 18.0, delay : Time::Span | Number = 0,
                   @voice_limit : Int32? = nil, @bus : Bus? = nil, @channel : Channel? = nil, @falloff = Falloff.new)
      @gain, @pitch, @range = gain.to_f32, pitch.to_f32, range.to_f64
      @delay = delay.is_a?(Time::Span) ? delay.total_seconds : delay.to_f64
      case at
      in Garnet::Entity     then @entity = at
      in Position           then @position = at
      in Garnet::Math::Vec3 then @position = Position.new(at)
      in Nil
      end
      unless (0_f32..1_f32).includes?(@gain) && @pitch.finite? && @pitch > 0 && @range.finite? && @range > 0
        raise ArgumentError.new("Cue requires unit gain, a positive pitch and a positive finite range")
      end
      raise ArgumentError.new("Cue delay must be finite and nonnegative") unless @delay.finite? && @delay >= 0
      raise ArgumentError.new("Cue voice limit must be positive") if (limit = @voice_limit) && limit < 1
    end
  end

  # Positional audio for a `Garnet::World`, with either of two mixers:
  #
  # - **`Audio::Output`** (`Plugin.new`, no mixer): works with
  #   `Audio::Plugin`, whose mixer runs on its own thread. Each frame the
  #   World sends listener and emitter transforms and cue commands through
  #   `Output`; placement runs on the mixer thread. Installs `Audio::Plugin`
  #   if needed.
  # - **A world-thread `Mixer`** (`Plugin.new(mixer)` or
  #   `Plugin.new(spatial_mixer)`): placement runs in the system itself and
  #   you pump the device after it. The mixer and spatial mixer become world
  #   resources.
  #
  # ```
  # world.add_plugin(Garnet::Audio::Scene::Plugin.new(three_dimensional: true))
  # camera << Garnet::Audio::Scene::Listener.new
  # speaker << Garnet::Audio::Scene::LoopSource.new(hum, range: 24.0)
  # world.emit(Garnet::Audio::Scene::Cue.new(bell, at: tower))
  # ```
  #
  # The `"audio.spatial"` system runs in the `Audio` phase (with `Output`
  # at order -10, before `Audio::Plugin` hands the frame's commands over).
  # Each frame it reads every `Listener`, places every `SpatialEmitter`,
  # reconciles `LoopSource` loops and plays the frame's `Cue` events.
  #
  # Removing a `LoopSource` or an owned `SpatialEmitter` (or destroying its
  # entity) stops its sound immediately, from a `World#on_remove` observer on
  # the World thread. Removing the plugin stops the loops it started;
  # caller-owned sounds are left alone.
  class Plugin
    include Garnet::Plugin

    private record Looping, revision : UInt64, cue : Audio::Cue

    @spatial : SpatialMixer?
    @listeners = [] of Garnet::Entity
    @playback : Playback?
    @scene = Garnet::Scene.new
    @order : Int32
    # Output mode: the World thread's view of the listeners and loops.
    @output : Output?
    @placed = [] of Audio::Listener
    @loops = {} of Garnet::EntityHandle => Looping
    @observers = [] of Garnet::Schedule::Registration

    # Places sounds with *spatial*, a world-thread spatial mixer. With
    # *three_dimensional*, positions use accumulated 3D transforms;
    # otherwise 2D scene transforms.
    def initialize(spatial : SpatialMixer, *, @three_dimensional : Bool = false, order : Int32 = 0)
      @spatial = spatial
      @order = order
    end

    # Creates a spatial mixer around *mixer*.
    def self.new(mixer : Mixer, *, three_dimensional : Bool = false, order : Int32 = 0) : self
      new(SpatialMixer.new(mixer), three_dimensional: three_dimensional, order: order)
    end

    # Places sounds through the World's `Audio::Output`, on the mixer thread.
    def initialize(*, @three_dimensional : Bool = false, order : Int32 = -10)
      @order = order
    end

    # Reports whether the plugin plays through `Audio::Output`.
    def output? : Bool
      @spatial.nil?
    end

    # The world-thread spatial mixer. Raises in `Output` mode.
    def spatial : SpatialMixer
      @spatial || raise Error.new("Audio::Scene::Plugin plays through Audio::Output, so it has no world-thread SpatialMixer")
    end

    # The underlying world-thread mixer. Raises in `Output` mode.
    def mixer : Mixer
      spatial.mixer
    end

    def build(world : Garnet::World) : Nil
      if spatial = @spatial
        world.add_resource(spatial)
        world.add_resource(spatial.mixer)
        @playback = Playback.new(world, spatial, @listeners, three_dimensional: @three_dimensional)
      else
        world.require_plugin(Audio::Plugin) { Audio::Plugin.new }
        @output = world.resource(Output)
        @observers << world.on_remove(LoopSource) { |entity, _| release(entity.handle) }
        @observers << world.on_remove(SpatialEmitter) { |_, emitter| release(emitter) }
      end
      world.schedule.add(:audio, @order, name: "audio.spatial") { |w, _| update(w) }
    end

    # Updates listeners, emitters and loops, then plays pending cues.
    def update(world : Garnet::World) : Nil
      if output = @output
        update(world, output)
      else
        @listeners.clear
        world.query(Listener) { |entity, _| @listeners << entity }
        @playback.try &.update
        world.events(Cue) { |cue| play(world, cue) }
      end
    end

    # Plays *cue* immediately on the world-thread mixer. Returns the voice,
    # or `nil` when inaudible, no voice is free or the voice limit is reached.
    def play(world : Garnet::World, cue : Cue) : Voice?
      mixer = spatial.mixer
      bus = cue.bus || mixer.master
      position = position_of(world, cue) || (return if cue.entity)
      return unless mixer.voice_available?
      return if (limit = cue.voice_limit) && mixer.voice_count >= limit
      at = mixer.sample_clock + (cue.delay * mixer.sample_rate).round.to_u64
      if position
        level, pan = spatial.mix_at(position, cue.range, cue.falloff)
        return if level.zero?
        mixer.play(cue.sound, bus: bus, gain: cue.gain * level, pitch: cue.pitch, pan: pan, at: at)
      else
        mixer.play(cue.sound, bus: bus, gain: cue.gain, pitch: cue.pitch, at: at)
      end
    end

    # Queues *cue* on `Audio::Output` and returns its `Audio::Cue`, or `nil`
    # when it was placed at an entity that is gone. Placed cues that no
    # listener hears finish with `CompletionKind::Skipped`.
    def play(world : Garnet::World, output : Output, cue : Cue) : Audio::Cue?
      channel = cue.channel || Channel::Effects
      if position = position_of(world, cue)
        playing = output.play_at(cue.sound, position, channel, range: cue.range, falloff: cue.falloff, gain: cue.gain, pitch: cue.pitch,
          delay: cue.delay, voice_limit: cue.voice_limit)
        {% if flag?(:garnet_profile) %}
          cue.entity.try { |entity| trace_request(world, output, playing, entity) }
        {% end %}
        playing
      elsif cue.entity.nil?
        output.play(cue.sound, channel, gain: cue.gain, pitch: cue.pitch, delay: cue.delay)
      end
    end

    def close(world : Garnet::World) : Nil
      @playback.try &.close
      @playback = nil
      @listeners.clear
      @observers.each &.close
      @observers.clear
      if output = @output
        @loops.each_value { |looping| output.stop(looping.cue) }
        @loops.clear
        @output = nil
      end
      if spatial = @spatial
        world.remove_resource(SpatialMixer) if world.resource?(SpatialMixer).same?(spatial)
        world.remove_resource(Mixer) if world.resource?(Mixer).same?(spatial.mixer)
      end
    end

    private def position_of(world : Garnet::World, cue : Cue) : Position?
      if entity = cue.entity
        return if entity.dead? || !entity.world.same?(world)
        Scene.position(@scene, entity, @three_dimensional)
      else
        cue.position
      end
    end

    # Output mode: sends this frame's listeners, emitter positions, loop
    # changes and cues. The listener list is reused, so a steady scene
    # queues commands without allocating.
    private def update(world : Garnet::World, output : Output) : Nil
      @placed.clear
      world.query(Listener) { |entity, _| @placed << Scene.listener(@scene, entity, @three_dimensional) }
      output.listeners = @placed
      world.events(Audio::CueFinished) do |done|
        # A loop that was skipped (no voice) or failed starts again when audible.
        @loops.reject! { |_, looping| looping.cue == done.cue }
      end
      world.query(SpatialEmitter) do |entity, emitter|
        place_output_emitter(output, entity, emitter)
      end
      world.query(LoopSource) do |entity, source|
        position = Scene.position(@scene, entity, @three_dimensional)
        revision = world.revision?(entity, LoopSource).not_nil!
        looping = @loops[entity.handle]?
        if looping && looping.revision != revision
          output.stop(looping.cue)
          @loops.delete(entity.handle)
          looping = nil
        end
        level, _ = Audio.mix_at(@placed, position, source.range, source.falloff)
        if level > 0
          if looping
            output.place(looping.cue, position, range: source.range, falloff: source.falloff, gain: source.gain)
            output.occlusion(looping.cue, source.occlusion)
          else
            cue = output.play_at(source.sound, position, Channel::Ambience, range: source.range, falloff: source.falloff, gain: source.gain, loop: true)
            output.occlusion(cue, source.occlusion) if source.occlusion > 0_f32
            {% if flag?(:garnet_profile) %}
              trace_request(world, output, cue, entity)
            {% end %}
            @loops[entity.handle] = Looping.new(revision, cue)
          end
        elsif looping
          {% if flag?(:garnet_profile) %}
            world.resource?(Profile::Recorder).try &.audio_voice(:culled, cue: looping.cue.id, entity: entity.handle, name: entity.name?)
          {% end %}
          output.stop(looping.cue)
          @loops.delete(entity.handle)
        end
      end
      world.events(Cue) { |cue| play(world, output, cue) }
    end

    {% if flag?(:garnet_profile) %}
      private def trace_request(world, output, cue, entity) : Nil
        output.profile_emitter(cue, entity)
        world.resource?(Profile::Recorder).try &.audio_voice(:queued, cue: cue.id, entity: entity.handle, name: entity.name?)
      end
    {% end %}

    private def place_output_emitter(output : Output, entity : Garnet::Entity, emitter : SpatialEmitter) : Nil
      cue = emitter.cue || return
      {% if flag?(:garnet_profile) %}
        output.profile_emitter(cue, entity, transient: true)
      {% end %}
      pos = Scene.position(@scene, entity, @three_dimensional)
      output.place(cue, pos, range: emitter.range, falloff: emitter.falloff, gain: emitter.gain)
      output.occlusion(cue, emitter.occlusion)
      if emitter.doppler > 0_f32 && (vel = emitter.velocity) && (listener = @placed.first?)
        shift = Audio.doppler_pitch(listener.position, Position.new(0, 0, 0), pos, vel, factor: emitter.doppler.to_f64)
        output.pitch(cue, shift)
      end
    end

    private def release(handle : Garnet::EntityHandle) : Nil
      looping = @loops.delete(handle) || return
      @output.try &.stop(looping.cue)
    end

    private def release(emitter : SpatialEmitter) : Nil
      return unless emitter.owned?
      cue = emitter.cue || return
      @output.try &.stop(cue)
    end
  end
end
