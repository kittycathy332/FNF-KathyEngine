package backend.midi;

typedef MidiScheduledEvent =
{
	var sample:Int;
	var message:MidiMessage;
	/** 事件在 MIDI 时间轴上的 tick（用于 beat 显示） */
	var tick:Int;
	/** 事件发生的绝对 beat 位置（tick / division） */
	var beat:Float;
}
