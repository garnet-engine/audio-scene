require "garnet-audio"
require "garnet-audio/plugin"
require "garnet-scene"

module Garnet::Audio::Scene
  # Associates a mixer voice with a scene entity, with linear 2D falloff.
  #
  # DEPRECATED: Use `SpatialEmitter`, which supports several listeners, 2D
  # and 3D placement and is updated by `Plugin`. `Emitter` is only updated
  # by the deprecated `Scene.sync(mixer, listener)`.
  #
  # *distance* is the radius in scene units at which gain reaches zero.
  # *gain* is a unitless multiplier from zero to one.
  struct Emitter < Garnet::Component
    getter voice : Voice, distance : Float32, gain : Float32

    def initialize(@voice, @distance, @gain = 1_f32)
      unless @distance.finite? && @distance > 0 && (0_f32..1_f32).includes?(@gain)
        raise ArgumentError.new("Audio emitter requires a finite positive distance and unit gain")
      end
    end
  end

  # Links a playing sound to the entity's world-space position.
  #
  # This is the spatial emitter API: `Plugin` (or `Scene.bind`/`Scene.sync`)
  # places the sound relative to every `Listener` each frame using the
  # selected falloff (squared by default) over *range* scene units.
  #
  # The sound is either a mixer `Voice` (with a world-thread `Mixer`) or an
  # `Audio::Cue` started through `Audio::Output` (with `Audio::Plugin`; the
  # cue is placed on the mixer thread with `Output#place`).
  #
  # By default the caller owns the sound and decides when it stops. With
  # *owned*, the entity owns it: removing the component or destroying the
  # entity stops it at once (without a completion event for a voice), which also
  # closes a streamed voice's decoder. `Plugin` and `Playback` do this from a `World#on_remove`
  # observer on the World thread; `Scene.bind` does not. Replacing the
  # component with a new value doesn't stop the previous sound.
  #
  # ```
  # music = mixer.play_stream("theme.flac", loop: true)
  # jukebox << Garnet::Audio::Scene::SpatialEmitter.new(music, owned: true)
  # world.destroy(jukebox) # stops the stream and closes its decoder
  #
  # engine = output.play_at(rumble, Garnet::Audio::Position.new(0, 0, 0), loop: true)
  # truck << Garnet::Audio::Scene::SpatialEmitter.new(engine, range: 30.0, owned: true)
  # ```
  struct SpatialEmitter < Garnet::Component
    getter range : Float64, gain : Float32, occlusion : Float32, doppler : Float32
    getter falloff : Falloff
    getter velocity : Position?
    # Reports whether removing the component stops its sound.
    getter? owned : Bool
    @target : Voice | Audio::Cue

    def initialize(voice : Voice, *, range : Number = 18.0, gain : Number = 1_f32, owned : Bool = false,
                   occlusion : Number = 0_f32, doppler : Number = 0_f32,
                   velocity : Audio::PositionLike? = nil, @falloff = Falloff.new)
      @target = voice
      @range, @gain, @owned = range.to_f64, gain.to_f32, owned
      @occlusion = occlusion.to_f32
      @doppler = doppler.to_f32
      @velocity = velocity.try { |vel| Position.from(vel) }
      check
    end

    # Places an `Audio::Output` cue (normally one started with
    # `Output#play_at`).
    def initialize(cue : Audio::Cue, *, range : Number = 18.0, gain : Number = 1_f32, owned : Bool = false,
                   occlusion : Number = 0_f32, doppler : Number = 0_f32,
                   velocity : Audio::PositionLike? = nil, @falloff = Falloff.new)
      @target = cue
      @range, @gain, @owned = range.to_f64, gain.to_f32, owned
      @occlusion = occlusion.to_f32
      @doppler = doppler.to_f32
      @velocity = velocity.try { |vel| Position.from(vel) }
      check
    end

    # The mixer voice. Raises when the emitter places an `Audio::Cue`.
    def voice : Voice
      voice? || raise Error.new("This SpatialEmitter places an Audio::Cue through Audio::Output; read #cue")
    end

    # The mixer voice, or `nil` when the emitter places an `Audio::Cue`.
    def voice? : Voice?
      @target.as?(Voice)
    end

    # The `Audio::Output` cue, or `nil` when the emitter places a voice.
    def cue : Audio::Cue?
      @target.as?(Audio::Cue)
    end

    private def check : Nil
      unless @range.finite? && @range > 0 && (0_f32..1_f32).includes?(@gain)
        raise ArgumentError.new("Spatial emitter requires a finite positive range and unit gain")
      end
      unless (0_f32..1_f32).includes?(@occlusion) && @doppler.finite? && @doppler >= 0_f32
        raise ArgumentError.new("Spatial emitter requires unit occlusion and nonnegative doppler")
      end
    end
  end

  # Updates listeners and emitters after simulation each frame. Add or remove
  # entities from *listeners* to change the active listeners at runtime.
  #
  # Prefer `Plugin`, which reads `Listener` components instead of a list.
  def self.bind(world : Garnet::World, mixer : SpatialMixer, listeners : Enumerable(Garnet::Entity),
                *, three_dimensional = false, order = 0) : Garnet::Schedule::Registration
    world.schedule.add(:audio, order) do
      sync(world, mixer, listeners, three_dimensional: three_dimensional)
    end
  end

  # Updates spatial voices for a scene immediately. Uses accumulated scene
  # transforms in the selected coordinate mode. Each listener faces along
  # its local forward axis, with local positive X toward the right speaker.
  def self.sync(world : Garnet::World, mixer : SpatialMixer, listeners : Enumerable(Garnet::Entity),
                *, three_dimensional = false) : Nil
    scene = Garnet::Scene.new
    # A plain loop: `next` inside `compact_map` here hit a Crystal 1.19.1
    # codegen error ("read before assignment") in some combined programs.
    placed = [] of Audio::Listener
    listeners.each do |entity|
      if entity.world.same?(world) && !entity.dead?
        placed << listener(scene, entity, three_dimensional)
      end
    end
    mixer.listeners = placed
    world.query(SpatialEmitter) do |entity, emitter|
      voice = emitter.voice? || next
      next unless mixer.active?(voice)
      mixer.place(
        voice,
        position: position(scene, entity, three_dimensional),
        range: emitter.range,
        falloff: emitter.falloff,
        gain: emitter.gain,
        velocity: emitter.velocity,
        doppler: emitter.doppler,
        occlusion: emitter.occlusion
      )
    end
  end

  # The audio listener at *entity*'s world transform: its origin, hearing
  # its local positive X axis on the right.
  protected def self.listener(scene, entity, three_dimensional) : Audio::Listener
    matrix = three_dimensional ? scene.world_transform_3d(entity) : scene.world_transform(entity)
    origin = matrix.transform(0_f32, 0_f32, 0_f32)
    right = matrix.transform(1_f32, 0_f32, 0_f32, 0_f32)
    Audio::Listener.new(Position.new(origin[0].to_f64, origin[1].to_f64, origin[2].to_f64),
      Position.new(right[0].to_f64, right[1].to_f64, right[2].to_f64))
  end

  protected def self.position(scene, entity, three_dimensional) : Position
    matrix = three_dimensional ? scene.world_transform_3d(entity) : scene.world_transform(entity)
    x, y, z, _ = matrix.transform(0_f32, 0_f32, 0_f32)
    Position.new(x.to_f64, y.to_f64, z.to_f64)
  end

  # Updates active `Emitter` voices using emitter positions in the world of *listener*.
  #
  # Pans along the listener’s local positive X axis and attenuates gain linearly
  # with distance. Raises `ArgumentError` for a detached listener or invalid axis.
  @[Deprecated("Use `SpatialEmitter` with `Plugin` or `Scene.sync(world, spatial, listeners)`.")]
  def self.sync(mixer : Mixer, listener : Garnet::Entity) : Nil
    owner = listener.world || raise ArgumentError.new("Audio listener requires a World")
    scene = Garnet::Scene.new
    matrix = scene.world_transform(listener)
    x, y = matrix.transform(0_f32, 0_f32)
    right_x, right_y = matrix.transform(1_f32, 0_f32)
    right_x -= x
    right_y -= y
    length = ::Math.hypot(right_x, right_y)
    unless length.finite? && length > 0
      raise ArgumentError.new("Audio listener requires a nonsingular right axis")
    end
    ux, uy = right_x / length, right_y / length
    owner.query(Emitter) do |entity, emitter|
      next unless mixer.active?(emitter.voice)
      sx, sy = scene.world_transform(entity).transform(0_f32, 0_f32)
      dx, dy = sx - x, sy - y
      pan = ((dx * ux + dy * uy) / emitter.distance).to_f32.clamp(-1_f32, 1_f32)
      falloff = (1_f32 - (::Math.hypot(dx, dy) / emitter.distance).to_f32).clamp(0_f32, 1_f32)
      mixer.pan(emitter.voice, pan)
      mixer.gain(emitter.voice, emitter.gain * falloff)
    end
  end
end

require "./playback"
require "./plugin"
