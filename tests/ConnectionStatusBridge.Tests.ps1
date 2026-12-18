# Run the actual bridge loop with private stdin/stdout and no listening pipe.
# The hello produces one expected failure; display notifications must not emit
# synthetic reconnect replies or forward presentation input to the transport.
if (-not ('WezboxConnectionStatus' -as [type])) { Add-Type -Path "$source/lib/ClientEvents.cs" }
$bridgeLoop = [WezboxPipeBridge].GetMethod('RunLoop', [Reflection.BindingFlags]'NonPublic,Static')
$originalInput = [Console]::In
$originalOutput = [Console]::Out
$inputFrames = [IO.StringReader]::new("{`"status`":`"READY`"}`n{`"status`":null}`n{`"status`":42}`n{`"status`":`"BOGUS`"}`n")
$outputFrames = [IO.StringWriter]::new()
$status = [WezboxConnectionStatus]::new('Work')
try {
    [Console]::SetIn($inputFrames)
    [Console]::SetOut($outputFrames)
    $bridgeLoop.Invoke($null, @(('wezbox-test-' + [guid]::NewGuid().ToString('N')), 'test-socket', 80, $status)) | Out-Null
    # Redirected output is silent, including OSC; inspect the renderer state to
    # verify valid input still works after invalid display-only notifications.
    $field = [WezboxConnectionStatus].GetField('state', [Reflection.BindingFlags]'NonPublic,Instance')
    Assert ($field.GetValue($status) -ceq 'READY') 'Bridge consumes display notifications after invalid states'
    Assert ($outputFrames.ToString().Length -eq 0) 'Redirected bridge produces no scrolling banner or OSC noise'
} finally {
    [Console]::SetIn($originalInput)
    [Console]::SetOut($originalOutput)
    $status.Dispose()
    $inputFrames.Dispose()
    $outputFrames.Dispose()
}
