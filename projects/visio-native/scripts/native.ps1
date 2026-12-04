# Reusable document operations. All task paths and content are supplied at runtime.
function Get-VisioApp {
 param([switch]$Create)
 try { return [Runtime.InteropServices.Marshal]::GetActiveObject('Visio.Application') }
 catch { if($Create){return New-Object -ComObject Visio.Application};throw 'No running Visio; start it or use -Create.' }
}
function Open-Target($App,[string]$Path) {
 foreach($d in $App.Documents){if($d.FullName -eq $Path){return $d}}
 if(-not [IO.File]::Exists($Path)){throw 'Target file does not exist'}
 return $App.Documents.Open($Path)
}
function Backup-Target {
 param($Doc,[string]$Directory,[switch]$SaveCurrentEdits)
 if(-not $Doc.Saved){if($SaveCurrentEdits){$null=$Doc.Save()}else{throw 'Unsaved edits: inspect current state before backup/mutation'}}
 if(-not [IO.File]::Exists($Doc.FullName)){throw 'Save the new document before creating a backup'}
 $null=[IO.Directory]::CreateDirectory($Directory)
 $name=[IO.Path]::GetFileNameWithoutExtension($Doc.Name)+'-'+[DateTime]::Now.ToString('yyyyMMdd-HHmmss-fff')+'.vsdx'
 $path=Join-Path $Directory $name
 [IO.File]::Copy($Doc.FullName,$path,$false)
 return $path
}
function Get-Page {
 param($Doc,[string]$Name,[switch]$Create)
 foreach($p in $Doc.Pages){if($p.Name -eq $Name){return $p}}
 if(-not $Create){throw "Page missing: $Name"}
 $p=$Doc.Pages.Add();$p.Name=$Name;$p.NameU=$Name;return $p
}
function Reset-Page($Page) {for($i=$Page.Shapes.Count;$i-ge 1;$i--){$null=$Page.Shapes.Item($i).Delete()}}
function Find-Shape($Page,[string]$Name) {foreach($s in $Page.Shapes){if($s.NameU -eq $Name){return $s}};return $null}
function Set-Cell($Shape,[string]$Cell,[string]$Formula) {$Shape.CellsU($Cell).FormulaU=$Formula}
function Set-Box($Shape,$X,$Y,$Width,$Height) {
 foreach($item in @(@('PinX',$X),@('PinY',$Y),@('Width',$Width),@('Height',$Height))){$Shape.CellsU($item[0]).ResultIU=[double]$item[1]}
}
function Put-Node($Page,[string]$Name,$Master,$X,$Y,$Width=.6,$Height=.5) {
 $s=Find-Shape $Page $Name
 if($null -eq $s){$s=$Page.Drop($Master,[double]$X,[double]$Y);$s.NameU=$Name;$s.Text=''}
 Set-Box $s $X $Y $Width $Height
 return $s
}
function Put-Text($Page,[string]$Name,$X,$Y,$Width,$Height,[string]$Text,$Size=11,[string]$Color='RGB(25,25,25)',[bool]$Bold=$false,[int]$Align=1) {
 $s=Find-Shape $Page $Name
 if($null -eq $s){$s=$Page.DrawRectangle(0,0,1,1);$s.NameU=$Name}
 Set-Box $s $X $Y $Width $Height;$s.Text=$Text
 Set-Cell $s 'LinePattern' '0';Set-Cell $s 'FillPattern' '0'
 Set-Cell $s 'Char.Font' 'FONT("Arial")';Set-Cell $s 'Char.AsianFont' 'FONT("Microsoft YaHei")'
 Set-Cell $s 'Char.Size' ($Size.ToString()+' pt');Set-Cell $s 'Char.Color' $Color
 Set-Cell $s 'Char.Style' $(if($Bold){'1'}else{'0'});Set-Cell $s 'Para.HorzAlign' ([string]$Align);Set-Cell $s 'VerticalAlign' '1'
 foreach($m in @('LeftMargin','RightMargin','TopMargin','BottomMargin')){Set-Cell $s $m '0.015 in'}
 return $s
}
function Put-Link($Page,[string]$Name,$From,$FX,$FY,$To,$TX,$TY,[string]$Color='RGB(80,100,120)',$Width=1,[bool]$Dashed=$false) {
 $s=Find-Shape $Page $Name
 if($null -eq $s){$s=$Page.DrawLine(0,0,1,1);$s.NameU=$Name}
 if(-not $s.OneD){throw "Named shape is not a connector: $Name"}
 $null=$s.CellsU('BeginX').GlueToPos($From,[double]$FX,[double]$FY)
 $null=$s.CellsU('EndX').GlueToPos($To,[double]$TX,[double]$TY)
 Set-Cell $s 'LineColor' $Color;Set-Cell $s 'LineWeight' ($Width.ToString()+' pt');Set-Cell $s 'BeginArrow' '0';Set-Cell $s 'EndArrow' '0'
 Set-Cell $s 'LinePattern' $(if($Dashed){'2'}else{'1'})
 return $s
}
function Put-Zone($Page,[string]$Name,$X1,$Y1,$X2,$Y2,[string]$Fill='RGB(235,244,250)') {
 $s=Find-Shape $Page $Name
 if($null -eq $s){$s=$Page.DrawRectangle([double]$X1,[double]$Y1,[double]$X2,[double]$Y2);$s.NameU=$Name}
 Set-Box $s (($X1+$X2)/2) (($Y1+$Y2)/2) ($X2-$X1) ($Y2-$Y1)
 Set-Cell $s 'FillForegnd' $Fill;Set-Cell $s 'FillPattern' '1';Set-Cell $s 'LineColor' 'RGB(170,180,190)';Set-Cell $s 'LineWeight' '.6 pt'
 $null=$s.SendToBack();return $s
}
function Export-Page($Page,[string]$Directory) {
 $null=[IO.Directory]::CreateDirectory($Directory)
 $safe=$Page.Name -replace '[<>:"/\\|?*]','_';$base=Join-Path $Directory $safe
 $null=$Page.Export($base+'.png');$null=$Page.Export($base+'.svg')
 return [pscustomobject]@{Page=$Page.Name;PNG=($base+'.png');SVG=($base+'.svg')}
}

function Get-CableColor([string]$Kind) {
 $colors=@{'100ge-optical'='RGB(255,217,101)';'25ge-optical'='RGB(0,176,240)';'10ge-optical'='RGB(0,176,80)';'ge-copper'='RGB(0,0,0)';'ib-ndr400g'='RGB(192,80,70)';'unknown'='RGB(136,136,136)'}
 if(-not $colors.ContainsKey($Kind)){throw 'Unknown cable category; use a supplied legend or unknown'}
 return $colors[$Kind]
}
function Put-FlowLink($Page,[string]$Name,$From,$FX,$FY,$To,$TX,$TY,[string]$Color='RGB(245,124,0)',$Width=1.6,[int]$Arrow=13) {
 $s=Put-Link $Page $Name $From $FX $FY $To $TX $TY $Color $Width $true
 Set-Cell $s 'EndArrow' ([string]$Arrow)
 return $s
}
