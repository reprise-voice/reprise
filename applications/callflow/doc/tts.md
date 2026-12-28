## TTS

### About TTS

#### Schema

Validator for the TTS (Text-to-speech) callflow action



Key | Description | Type | Default | Required | Support Level
--- | ----------- | ---- | ------- | -------- | -------------
`answer` | Whether to answer the call before playing the recording (if an 'id' is set). Not used in an audio macro | `boolean()` |   | `false` |  
`endless_playback` | Loop the media until canceled | `boolean()` |   | `false` |  
`engine` | What TTS engine to use | `string('flite' \| 'google' \| 'ispeech' \| 'voicefabric')` |   | `false` |  
`id` | Media ID of a recording of the text, played instead of speaking the text while the caller waits | `string()` |   | `false` |  
`language` | The language of the speaker | `string()` |   | `false` |  
`loop_count` | How many times to play the recording (if an 'id' is set). Not used in an audio macro | `integer(1..)` |   | `false` |  
`skip_module` | When set to true this callflow action is skipped, advancing to the wildcard branch (if any) | `boolean()` |   | `false` |  
`terminators.[]` |   | `string()` |   | `false` |  
`terminators` | What DTMF can terminate playback of the audio | `array(string())` | `["1", "2", "3", "4", "5", "6", "7", "8", "9", "*", "0", "#"]` | `false` |  
`text` | The text to speak | `string(1..3000)` |   | `true` |  
`voice` | What voice to use when speaking the text | `string()` | `female` | `false` |  



