require "spec"
require "../src/garnet-audio-scene"

private alias AP = Garnet::Audio::Scene
private alias AudioTransform = Garnet::Scene::Components::Transform

# A short 16-bit stereo PCM WAV of silence, for streamed voices.
private def silent_wav(frames = 4800, rate = 48_000) : Bytes
  data = frames * 4
  io = IO::Memory.new
  io << "RIFF"
  io.write_bytes((36 + data).to_u32, IO::ByteFormat::LittleEndian)
  io << "WAVEfmt "
  {16_u32, 1_u16, 2_u16, rate.to_u32, (rate * 4).to_u32, 4_u16, 16_u16}.each do |field|
    io.write_bytes(field, IO::ByteFormat::LittleEndian)
  end
  io << "data"
  io.write_bytes(data.to_u32, IO::ByteFormat::LittleEndian)
  io.write(Bytes.new(data))
  io.to_slice
end

describe Garnet::Audio::Scene::Plugin do
  it "uses Listener components to place SpatialEmitters and loops in the Audio phase" do
    mixer = Garnet::Audio::Mixer.new
    world = Garnet::World.new
    plugin = world.add_plugin(AP::Plugin.new(mixer))
    world.resource(Garnet::Audio::Mixer).should be(mixer)
    world.resource(Garnet::Audio::SpatialMixer).should be(plugin.spatial)
    world.schedule.systems.map(&.name).should contain("audio.spatial")
    voice = mixer.play(Garnet::Audio::Sound.new(Slice[1_f32, 1_f32, 1_f32, 1_f32]), gain: 0_f32, loop_frames: {0, 2})
    world.spawn(AP::SpatialEmitter.new(voice, range: 4.0), AudioTransform.new(x: 2_f32))
    output = Slice(Float32).new(2)

    world.frame(0_f32)
    mixer.render(output)
    output.to_a.should eq([0_f32, 0_f32]) # no listener yet

    listener = world.spawn(AP::Listener.new)
    world.frame(0_f32)
    mixer.render(output)
    output[0].should be_close(0.03_f32, 0.0001_f32)
    output[1].should be_close(0.25_f32, 0.0001_f32)

    world.spawn(AP::LoopSource.new(Garnet::Audio::Sound.new(Slice[1_f32, 1_f32])))
    world.frame(0_f32)
    mixer.voice_count.should eq(2)
    world.destroy(listener)
    world.frame(0_f32)
    mixer.voice_count.should eq(1)
    world.remove_plugin(AP::Plugin)
    mixer.active?(voice).should be_true
    world.resource?(Garnet::Audio::Mixer).should be_nil
  end

  it "plays Cue events at entities, positions or unplaced" do
    mixer = Garnet::Audio::Mixer.new(max_voices: 4)
    world = Garnet::World.new
    world.add_plugin(AP::Plugin.new(mixer))
    world.spawn(AP::Listener.new)
    clip = Garnet::Audio::Sound.new(Slice[1_f32, 1_f32])
    near = world.spawn(AudioTransform.new(x: 2_f32))
    far = world.spawn(AudioTransform.new(x: 100_f32))
    world.emit(AP::Cue.new(clip, at: near, range: 4))
    world.emit(AP::Cue.new(clip, at: far, range: 4))
    world.emit(AP::Cue.new(clip, at: Garnet::Audio::Position.new(-2.0, 0.0, 0.0), range: 4))
    world.emit(AP::Cue.new(clip, gain: 0.5))
    world.frame(0_f32)
    mixer.voice_count.should eq(3)
    output = Slice(Float32).new(2)
    mixer.render(output)
    # Mirrored placements balance; the unplaced cue adds 0.5 to each side.
    output[0].should be_close(output[1], 0.0001_f32)
    output[0].should be > 0.5_f32
    world.frame(0_f32)
    mixer.drain_events
    mixer.voice_count.should eq(0) # each cue plays once
    expect_raises(ArgumentError) { AP::Cue.new(clip, gain: 2) }
  end
  it "stops a LoopSource voice as soon as the component is removed or its entity destroyed" do
    mixer = Garnet::Audio::Mixer.new
    world = Garnet::World.new
    world.add_plugin(AP::Plugin.new(mixer))
    world.spawn(AP::Listener.new)
    hum = Garnet::Audio::Sound.new(Slice[1_f32, 1_f32])
    removed = world.spawn(AP::LoopSource.new(hum), AudioTransform.new)
    destroyed = world.spawn(AP::LoopSource.new(hum), AudioTransform.new)
    world.frame(0_f32)
    mixer.voice_count.should eq(2)

    # No frame in between: the observer releases on the spot.
    world.remove(removed, AP::LoopSource)
    mixer.voice_count.should eq(1)
    world.destroy(destroyed)
    mixer.voice_count.should eq(0)
    mixer.drain_events.should be_empty # private loops stop silently
    world.frame(0_f32)
    mixer.voice_count.should eq(0)
    world.close
  end

  it "stops owned SpatialEmitter voices, including streams, on removal and leaves borrowed ones alone" do
    mixer = Garnet::Audio::Mixer.new
    world = Garnet::World.new
    world.add_plugin(AP::Plugin.new(mixer))
    clip = Garnet::Audio::Sound.new(Slice[1_f32, 1_f32, 1_f32, 1_f32])
    borrowed = mixer.play(clip, loop_frames: {0, 2})
    owned = mixer.play(clip, loop_frames: {0, 2})
    stream = mixer.play_stream(Garnet::Content::MemorySource.new(silent_wav), loop: true)
    keep = world.spawn(AP::SpatialEmitter.new(borrowed), AudioTransform.new)
    drop = world.spawn(AP::SpatialEmitter.new(owned, owned: true), AudioTransform.new)
    music = world.spawn(AP::SpatialEmitter.new(stream, owned: true), AudioTransform.new)
    world.frame(0_f32)

    world.remove(keep, AP::SpatialEmitter)
    mixer.active?(borrowed).should be_true
    world.remove(drop, AP::SpatialEmitter)
    mixer.active?(owned).should be_false
    world.destroy(music)
    mixer.active?(stream).should be_false # its decoder is closed
    mixer.voice_count.should eq(1)
    world.close
  end

  it "stops observing removals once the plugin is removed" do
    mixer = Garnet::Audio::Mixer.new
    world = Garnet::World.new
    world.add_plugin(AP::Plugin.new(mixer))
    voice = mixer.play(Garnet::Audio::Sound.new(Slice[1_f32, 1_f32]), loop_frames: {0, 1})
    entity = world.spawn(AP::SpatialEmitter.new(voice, owned: true))
    world.remove_plugin(AP::Plugin)
    world.destroy(entity)
    mixer.active?(voice).should be_true
  end
end
