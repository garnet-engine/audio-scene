require "spec"
require "../src/garnet-audio-scene"

private alias AS = Garnet::Audio::Scene
private alias A = Garnet::Audio
private alias Transform = Garnet::Scene::Components::Transform

private def tone(frames = 4800)
  A::Sound.new(Slice(Float32).new(frames * 2, 0.5_f32))
end

private def energy(block : Slice(Float32)) : {Float64, Float64}
  left = right = 0.0
  (block.size // 2).times do |frame|
    left += block[frame * 2].abs
    right += block[frame * 2 + 1].abs
  end
  {left, right}
end

# A World with a device-less Audio::Plugin and the scene plugin in Output mode.
private def output_world : {Garnet::World, A::Headless, AS::Plugin}
  world = Garnet::World.new
  audio = A::Plugin.new(device: false)
  world.add_plugin(audio)
  scene = world.add_plugin(AS::Plugin.new)
  {world, audio.headless.not_nil!, scene}
end

describe "Audio::Scene::Plugin with Audio::Output" do
  it "installs Audio::Plugin and has no world-thread mixer" do
    world = Garnet::World.new
    plugin = world.add_plugin(AS::Plugin.new)
    plugin.output?.should be_true
    world.plugin?(A::Plugin).should_not be_nil
    world.resource?(A::Mixer).should be_nil
    expect_raises(A::Error, /Audio::Output/) { plugin.spatial }
    world.close
  end

  it "places cue events at entities on the mixer side" do
    world, headless, _ = output_world
    world.spawn(AS::Listener.new, Transform.new)
    crate = world.spawn(Transform.new(x: 3_f32))
    world.emit(AS::Cue.new(tone, at: crate, range: 8))
    world.frame(0.002_f32)
    left, right = energy(headless.last)
    right.should be > left * 2
    world.close
  end

  it "honours delay and voice limits on cue events" do
    world, headless, _ = output_world
    world.spawn(AS::Listener.new, Transform.new)
    finished = [] of A::CueFinished
    world.schedule.add(:post_update) { |w, _| w.events(A::CueFinished) { |event| finished << event } }
    world.emit(AS::Cue.new(tone, at: A::Position.new(0, 0, 0), delay: 0.002))
    world.frame(0.002_f32) # 96 frames, all before the delay
    headless.last.all?(&.zero?).should be_true
    world.frame(0.002_f32)
    headless.last.any?(&.zero?).should be_false

    world.emit(AS::Cue.new(tone, at: A::Position.new(0, 0, 0), voice_limit: 1))
    world.frame(0.002_f32)
    world.frame(0_f32)
    finished.map(&.kind).should eq([A::CompletionKind::Skipped])
    world.close
  end

  it "follows moving listeners and SpatialEmitters holding output cues" do
    world, headless, _ = output_world
    listener = world.spawn(AS::Listener.new, Transform.new)
    output = world.resource(A::Output)
    hum = output.play_at(tone(200_000), A::Position.new(0, 0, 0), range: 10, loop: true)
    truck = world.spawn(AS::SpatialEmitter.new(hum, range: 10.0, owned: true), Transform.new(x: -5_f32))
    world.frame(0.002_f32)
    left, right = energy(headless.last)
    left.should be > right * 2

    truck << Transform.new(x: 5_f32)
    world.frame(0.002_f32)
    left, right = energy(headless.last)
    right.should be > left * 2

    listener << Transform.new(x: 40_f32)
    world.frame(0.002_f32)
    energy(headless.last).sum.should eq(0)

    world.destroy(truck) # owned: the cue stops
    world.frame(0_f32)
    world.frame(0_f32)
    headless.engine.voice(hum).should be_nil
    world.close
  end

  it "starts, places and stops LoopSource loops by audibility" do
    world, headless, _ = output_world
    listener = world.spawn(AS::Listener.new, Transform.new)
    source = world.spawn(AS::LoopSource.new(tone(100), range: 6.0), Transform.new(x: 2_f32))
    world.frame(0.002_f32)
    headless.engine.mixer.voice_count.should eq(1)
    energy(headless.last).sum.should be > 0

    listener << Transform.new(x: 50_f32) # out of range: the loop stops
    world.frame(0.002_f32)
    world.frame(0.002_f32)
    headless.engine.mixer.voice_count.should eq(0)

    listener << Transform.new
    world.frame(0.002_f32)
    headless.engine.mixer.voice_count.should eq(1)
    source.delete(AS::LoopSource)
    world.frame(0.002_f32)
    world.frame(0.002_f32)
    headless.engine.mixer.voice_count.should eq(0)
    world.close
  end

  it "keeps SpatialEmitter's voice API for world-thread mixers" do
    mixer = A::Mixer.new
    voice = mixer.play(tone)
    emitter = AS::SpatialEmitter.new(voice)
    emitter.voice.should eq(voice)
    emitter.cue.should be_nil
    cued = AS::SpatialEmitter.new(A::Cue.new(7))
    cued.voice?.should be_nil
    expect_raises(A::Error, /#cue/) { cued.voice }
    expect_raises(ArgumentError) { AS::Cue.new(tone, delay: -1) }
    expect_raises(ArgumentError) { AS::Cue.new(tone, voice_limit: 0) }
  end

  it "applies delay and voice limits with a world-thread mixer" do
    mixer = A::Mixer.new
    world = Garnet::World.new
    plugin = world.add_plugin(AS::Plugin.new(mixer))
    world.spawn(AS::Listener.new)
    world.frame(0_f32) # reads the listener
    delayed = plugin.play(world, AS::Cue.new(tone, at: A::Position.new(1, 0, 0), delay: 0.001)).not_nil!
    block = Slice(Float32).new(96)
    mixer.render(block)
    block.all?(&.zero?).should be_true # 48 frames before the 48-frame delay
    mixer.active?(delayed).should be_true
    plugin.play(world, AS::Cue.new(tone, voice_limit: 1)).should be_nil
    world.close
  end
end

describe "Scene distance profiles" do
  it "uses the same profile for events, loops and attached cues as the listener moves" do
    world, headless, _ = output_world
    listener = world.spawn(AS::Listener.new, Transform.new)
    profile = A::Falloff.new(0.5)
    point = A::Position.new(6, 0, 0)
    output = world.resource(A::Output)
    hum = output.play_at(tone, point, range: 8, loop: true)
    world.spawn(AS::SpatialEmitter.new(hum, range: 8, falloff: profile), Transform.new(x: 6_f32))
    world.spawn(AS::LoopSource.new(tone, range: 8.0, falloff: profile), Transform.new(x: 6_f32))
    world.emit(AS::Cue.new(tone, at: point, range: 8, falloff: profile))
    world.frame(0.002_f32)
    headless.last[1].should be_close(0.375, 0.0001)
    listener << Transform.new(x: -2_f32)
    world.frame(0.002_f32)
    energy(headless.last).sum.should eq(0)
    listener << Transform.new
    world.frame(0.002_f32)
    headless.last[1].should be_close(0.375, 0.0001)
  ensure
    world.try(&.close)
  end

  it "uses the same profile for world-thread emitters, loops and events" do
    mixer = A::Mixer.new
    world = Garnet::World.new
    world.add_plugin(AS::Plugin.new(mixer))
    world.spawn(AS::Listener.new)
    profile = A::Falloff.new(0.5)
    voice = mixer.play(tone)
    world.spawn(AS::SpatialEmitter.new(voice, range: 8, falloff: profile), Transform.new(x: 6_f32))
    world.spawn(AS::LoopSource.new(tone, range: 8.0, falloff: profile), Transform.new(x: 6_f32))
    world.emit(AS::Cue.new(tone, at: A::Position.new(6, 0, 0), range: 8, falloff: profile))
    world.frame(0_f32)
    samples = Slice(Float32).new(2)
    mixer.render(samples)
    samples[1].should be_close(0.375, 0.0001)
  ensure
    world.try(&.close)
    mixer.try(&.close)
  end
end

{% if flag?(:garnet_profile) %}
  describe "Scene audio in player profiles" do
    it "tracks named emitters and retains the correct identities through culling and slot reuse" do
      world, headless, _ = output_world
      recorder = Garnet::Profile::Recorder.new(window: 4)
      recorder.attach(world)
      listener = world.spawn(AS::Listener.new, Transform.new)
      source = world.spawn(Garnet::Name.new("Waterfall"), AS::LoopSource.new(tone(100), range: 6.0), Transform.new(x: 2_f32))
      bell = world.spawn(Garnet::Name.new("Bell"), Transform.new(x: 1_f32))
      old_handle = bell.handle
      world.emit(AS::Cue.new(tone(300), at: bell))
      world.emit(AS::Cue.new(tone, at: source, voice_limit: 1))
      output = world.resource(A::Output)
      motor = output.play_at(tone, A::Position.new(0, 0, 0), loop: true)
      vehicle = world.spawn(Garnet::Name.new("Boat"), AS::SpatialEmitter.new(motor), Transform.new)
      start = Time.instant
      world.frame(0.002_f32)
      recorder.end_frame(world, start)
      world.destroy(bell)
      world.spawn(Garnet::Name.new("Replacement"), Transform.new)
      vehicle << Transform.new(x: 52_f32)
      listener << Transform.new(x: 50_f32)
      start = Time.instant
      world.frame(0.01_f32)
      recorder.end_frame(world, start)
      io = IO::Memory.new
      recorder.session.write(io)
      io.rewind
      session = Garnet::Profile::Session.read(io)
      rows = session.audio_voices
      boat = rows.find! { |row| row.cue == motor.id && row.state.playing? }
      boat.entity.should eq(vehicle.handle)
      moved = rows.find! { |row| row.cue == motor.id && row.frame == 1 }
      moved.voice.should eq(boat.voice)
      moved.entity.should eq(vehicle.handle)
      (moved.pan || raise "missing pan").should be > 0
      boat.voice.should eq(headless.engine.voice(motor).try(&.serial))
      waterfall = rows.select { |row| row.entity == source.handle }
      waterfall.any? { |row| row.state.skipped? && row.voice.nil? }.should be_true
      playing = waterfall.find!(&.state.playing?)
      waterfall.find!(&.state.culled?).cue.should eq(playing.cue)
      waterfall.find!(&.state.stopped?).voice.should eq(playing.voice)
      strike = rows.select { |row| row.entity == old_handle }
      strike.map(&.state.to_s).should eq(["Queued", "Playing", "Finished"])
      strike.map { |row| session.name(row.name || raise "no label") }.uniq.should eq(["Bell"])
    ensure
      world.try &.close
    end
  end
{% end %}
