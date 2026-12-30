module Garnet::Audio::Scene
  # Loops the complete clip while audible to a listener of the scene playback.
  struct LoopSource < Garnet::Component
    getter falloff : Falloff
    getter sound : Sound, range : Float64, gain : Float32, occlusion : Float32

    def initialize(@sound, *, @range = 18.0, @gain = 1_f32, occlusion : Number = 0_f32, @falloff = Falloff.new)
      @occlusion = occlusion.to_f32
      unless @range.finite? && @range > 0 && (0_f32..1_f32).includes?(@gain) && (0_f32..1_f32).includes?(@occlusion)
        raise ArgumentError.new("Loop source requires a finite positive range, unit gain, and unit occlusion")
      end
    end
  end

  # Owns the loop voices for one world and spatial mixer.
  #
  # `Plugin` uses one internally, with listeners taken from `Listener`
  # components. Use a playback directly only for an explicit listener list.
  #
  # Voices are released deterministically, on the World thread, from
  # `World#on_remove` observers: removing a `LoopSource` (or destroying its
  # entity) stops its loop at once, and removing an owned `SpatialEmitter`
  # stops its voice. `#close` removes the observers.
  class Playback
    private record Target, revision : UInt64, sound : Sound, gain : Float32, pan : Float32, occlusion : Float32
    private record Playing, revision : UInt64, voice : Voice

    @playing = {} of Garnet::EntityHandle => Playing
    @targets = {} of Garnet::EntityHandle => Target
    @scene = Garnet::Scene.new
    @registration : Garnet::Schedule::Registration?
    @observers : Array(Garnet::Schedule::Registration)
    @closed = false

    def initialize(@world : Garnet::World, @spatial : SpatialMixer, @listeners : Enumerable(Garnet::Entity),
                   *, @three_dimensional = false)
      @observers = [
        @world.on_remove(LoopSource) { |entity, _| release(entity.handle) },
        @world.on_remove(SpatialEmitter) { |_, emitter| release(emitter) },
      ]
    end

    # Registers update in the audio phase. Keep the registration to unschedule it.
    def bind(*, order = 0) : Garnet::Schedule::Registration
      raise Error.new("Scene playback is closed") if @closed
      registration = @world.schedule.add(:audio, order) { update }
      @registration.try &.close
      @registration = registration
    end

    # Reconciles borrowed spatial emitters and privately owned loops before rendering.
    def update : Nil
      return if @closed
      Scene.sync(@world, @spatial, @listeners, three_dimensional: @three_dimensional)
      mixer = @spatial.mixer
      @targets.clear
      @world.query(LoopSource) do |entity, source|
        next if entity.dead?
        position = Scene.position(@scene, entity, @three_dimensional)
        level, pan = @spatial.mix_at(position, source.range, source.falloff)
        gain = level * source.gain
        if gain > 0
          revision = @world.revision?(entity, LoopSource).not_nil!
          @targets[entity.handle] = Target.new(revision, source.sound, gain, pan, source.occlusion)
        end
      end

      # Release obsolete voices before competing sources request their slots.
      @playing.reject! do |handle, playing|
        if mixer.active?(playing.voice)
          next false if @targets[handle]?.try(&.revision) == playing.revision
          mixer.stop(playing.voice, notify: false)
        end
        true
      end
      @targets.each do |handle, target|
        if playing = @playing[handle]?
          mixer.gain(playing.voice, target.gain)
          mixer.pan(playing.voice, target.pan)
          mixer.occlusion(playing.voice, target.occlusion)
        elsif mixer.voice_available?
          voice = mixer.play(target.sound, gain: target.gain, pan: target.pan, loop_frames: {0, target.sound.frames})
          mixer.occlusion(voice, target.occlusion) if target.occlusion > 0_f32
          @playing[handle] = Playing.new(target.revision, voice)
        end
      end
    end

    # Stops every privately owned voice immediately. Subsequent updates do nothing.
    def close : Nil
      @registration.try &.close
      @registration = nil
      @observers.each &.close
      mixer = @spatial.mixer
      @playing.each_value do |playing|
        mixer.stop(playing.voice, notify: false) if mixer.active?(playing.voice)
      end
      @playing.clear
      @targets.clear
      @closed = true
    end

    # Reports whether `#close` has run.
    def closed? : Bool
      @closed
    end

    # Stops the loop started for the entity behind *handle*, if any.
    private def release(handle : Garnet::EntityHandle) : Nil
      return if @closed
      playing = @playing.delete(handle) || return
      mixer = @spatial.mixer
      mixer.stop(playing.voice, notify: false) if mixer.active?(playing.voice)
    end

    # Stops the voice of an owned emitter that was removed.
    private def release(emitter : SpatialEmitter) : Nil
      return if @closed || !emitter.owned?
      voice = emitter.voice? || return
      mixer = @spatial.mixer
      mixer.stop(voice, notify: false) if mixer.active?(voice)
    end
  end
end
