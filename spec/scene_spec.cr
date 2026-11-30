require "spec"
require "../src/garnet-audio-scene"

alias AS = Garnet::Audio::Scene
alias AudioSceneComponents = Garnet::Scene::Components

it "uses accumulated transforms to attenuate and pan active emitters" do
  mixer = Garnet::Audio::Mixer.new
  world = Garnet::World.new
  root = world.create
  parent = world.create(root)
  listener = world.create(root)
  source = world.create(parent)
  parent << AudioSceneComponents::Transform.new(x: 40_f32)
  listener << AudioSceneComponents::Transform.new(x: 10_f32)
  source << AudioSceneComponents::Transform.new(x: 20_f32)
  voice = mixer.play(Garnet::Audio::Sound.new(Slice[1_f32, 1_f32]))
  source << AS::Emitter.new(voice, distance: 100_f32)
  AS.sync(mixer, listener)

  block = Slice(Float32).new(2)
  mixer.render(block)
  block.to_a.should eq([0.25_f32, 0.5_f32])
  AS.sync(mixer, listener)
end

it "updates spatial emitters from accumulated 3D poses on the world schedule" do
  mixer = Garnet::Audio::Mixer.new
  spatial = Garnet::Audio::SpatialMixer.new(mixer)
  world = Garnet::World.new
  listener = world.create
  parent = world.create
  source = world.create(parent)
  transform = Garnet::Math::Mat4.identity.translate(2_f32, 0_f32, 0_f32)
  parent << AudioSceneComponents::Transform3D.new(transform)
  voice = mixer.play(Garnet::Audio::Sound.new(Slice[1_f32, 1_f32, 1_f32, 1_f32]))
  source << AS::SpatialEmitter.new(voice, range: 4.0)
  AS.bind(world, spatial, [listener], three_dimensional: true)

  world.schedule.advance(0_f32)
  output = Slice(Float32).new(2)
  mixer.render(output)
  output[0].should be_close(0.03_f32, 0.0001_f32)
  output[1].should be_close(0.25_f32, 0.0001_f32)
  mixer.active?(voice).should be_true

  world.destroy(listener)
  world.schedule.advance(0_f32)
  mixer.render(output)
  output.to_a.should eq([0_f32, 0_f32])
end

it "reconciles audible loops and preserves borrowed voices and completion capacity" do
  mixer = Garnet::Audio::Mixer.new(max_voices: 2)
  spatial = Garnet::Audio::SpatialMixer.new(mixer)
  world = Garnet::World.new
  listener = world.create
  listeners = [listener]
  owner = AS::Playback.new(world, spatial, listeners)
  sound = Garnet::Audio::Sound.new(Slice[1_f32, 1_f32])
  borrowed = mixer.play(sound, gain: 0_f32, loop_frames: {0, 1})
  world.create << AS::SpatialEmitter.new(borrowed, gain: 0_f32)
  source = world.create
  source << AS::LoopSource.new(sound, range: 4.0)
  output = Slice(Float32).new(4)
  owner.update
  mixer.render(output)
  output.to_a.should eq([1_f32] * 4)

  listener << AudioSceneComponents::Transform.new(x: 2_f32)
  owner.update
  mixer.render(output)
  output[0].should be_close(0.25_f32, 0.0001_f32)
  output[1].should be_close(0.03_f32, 0.0001_f32)

  listeners.clear
  owner.update
  mixer.voice_count.should eq(1)
  mixer.render(output)
  output.to_a.should eq([0_f32] * 4)
  listeners << listener
  source << AS::LoopSource.new(sound, range: 4.0)
  owner.update
  replacement = Garnet::Audio::Sound.new(Slice[-1_f32, -1_f32])
  source << AS::LoopSource.new(replacement, range: 4.0)
  owner.update
  mixer.render(output)
  output[0].should be_close(-0.25_f32, 0.0001_f32)
  source.delete(AS::LoopSource)
  owner.update
  mixer.voice_count.should eq(1)
  source << AS::LoopSource.new(sound)
  owner.update
  world.destroy(source)
  owner.update
  mixer.voice_count.should eq(1)
  world.create << AS::LoopSource.new(sound)
  registration = owner.bind
  world.schedule.advance(0_f32)
  mixer.voice_count.should eq(2)
  owner.close
  registration.closed?.should be_true
  owner.close
  world.schedule.advance(0_f32)
  mixer.voice_count.should eq(1)
  mixer.active?(borrowed).should be_true
  mixer.voice_available?.should be_true
end

it "retries after independent completions are consumed by the mixer owner" do
  mixer = Garnet::Audio::Mixer.new(max_voices: 1)
  world = Garnet::World.new
  owner = AS::Playback.new(world, Garnet::Audio::SpatialMixer.new(mixer), [world.create])
  sound = Garnet::Audio::Sound.new(Slice[1_f32, 1_f32])
  voice = mixer.play(sound)
  world.create << AS::LoopSource.new(sound)
  owner.update
  mixer.render(Slice(Float32).new(2))
  owner.update
  mixer.voice_count.should eq(0)
  mixer.drain_events.map(&.voice).should eq([voice])
  owner.update
  mixer.voice_count.should eq(1)
  owner.close
  mixer.voice_count.should eq(0)
end

it "preserves loop position across updates and restarts a reattached source at frame zero" do
  mixer = Garnet::Audio::Mixer.new(max_voices: 1)
  world = Garnet::World.new
  listener = world.create
  owner = AS::Playback.new(world, Garnet::Audio::SpatialMixer.new(mixer), [listener])
  clip = Garnet::Audio::Sound.new(Slice[1_f32, 1_f32, -1_f32, -1_f32])
  source = world.create
  loop_source = AS::LoopSource.new(clip)
  source << loop_source
  owner.update
  output = Slice(Float32).new(2)
  mixer.render(output)
  output.to_a.should eq([1_f32, 1_f32])
  owner.update
  mixer.render(output)
  output.to_a.should eq([-1_f32, -1_f32])
  mixer.render(output)
  source.delete(AS::LoopSource)
  source << loop_source
  owner.update
  mixer.render(output)
  output.to_a.should eq([1_f32, 1_f32])
  owner.close
end
