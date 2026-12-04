# Isolated, fictional fixture; call only with a new output path.
function Invoke-VisioDemo {
 param([string]$StencilPath,[string]$MasterName,[string]$OutputPath,[string]$OutputDirectory)
 if([IO.File]::Exists($OutputPath)){throw 'Demo output exists; choose a new isolated path'}
 $app=Get-VisioApp -Create
 $st=$null;$openedStencil=$false;$doc=$null
 try {
  foreach($d in $app.Documents){if($d.FullName -eq $StencilPath){$st=$d;break}}
  if($null -eq $st){$st=$app.Documents.OpenEx($StencilPath,66);$openedStencil=$true}
  $master=$st.Masters.ItemU($MasterName)
  $doc=$app.Documents.Add('');$original=$doc.Pages.Item(1);$original.Name='Keep';$original.NameU='Keep'
  $null=Put-Text $original 'keep-text' 4 4 5 .6 'Synthetic original page - preserve' 16
  $null=$doc.SaveAs($OutputPath)
  $backup=Backup-Target $doc (Join-Path $OutputDirectory 'backup')
  $exports=@();$checks=@()
  foreach($mode in @('Layout','Logical','Flow')){
   $p=Get-Page $doc $mode -Create
   $p.PageSheet.CellsU('PageWidth').ResultIU=[double]8;$p.PageSheet.CellsU('PageHeight').ResultIU=[double]6
   $null=Put-Zone $p 'lab-zone' 1 1 7 5.4
   $null=Put-Text $p 'title' 4 5.65 7 .35 ("Fictional network lab - "+$mode) 18 'RGB(25,25,25)' $true
   $a=Put-Node $p 'lab-a' $master 2.5 4 .65 .5
   $b=Put-Node $p 'lab-b' $master 5.5 2.5 .65 .5
   $null=Put-Text $p 'label-a' 2.5 4.6 2.7 .5 "LAB-A`n192.0.2.1/29" 12
   $null=Put-Text $p 'label-b' 5.5 1.8 2.7 .5 "LAB-B`n192.0.2.2/29" 12
   if($mode -ne 'Layout'){
    $edge=Put-Link $p 'cable-link' $a 1 .5 $b .5 1 (Get-CableColor '25ge-optical') 1.2
    # A repeated ordinary-line update must remove stale arrows, without duplicating a shape.
    Set-Cell $edge 'BeginArrow' '13';Set-Cell $edge 'EndArrow' '13';$edgeID=$edge.ID
    $edge=Put-Link $p 'cable-link' $a 1 .5 $b .5 1 (Get-CableColor '25ge-optical') 1.2
    if($edge.ID -ne $edgeID -or $edge.CellsU('BeginArrow').ResultIU -ne 0 -or $edge.CellsU('EndArrow').ResultIU -ne 0){throw 'Ordinary link arrow reset failed'}
    $null=Put-Text $p 'cable-legend' 4 .72 6 .3 'Cable: cyan = 25GE optical (fictional)' 10
   }
   if($mode -eq 'Flow'){
    $forward=Put-FlowLink $p 'flow-out' $a 1 .8 $b .2 1 'RGB(245,124,0)'
    $reverse=Put-FlowLink $p 'flow-back' $b .8 1 $a 1 .2 'RGB(123,44,191)'
    if($forward.CellsU('EndArrow').ResultIU -eq 0 -or $reverse.CellsU('EndArrow').ResultIU -eq 0){throw 'Flow arrows missing'}
    $null=Put-Text $p 'flow-legend' 4 .35 6 .3 'Flow arrows: orange outbound / purple return' 10
   }
   $id=(Find-Shape $p 'label-b').ID;$count=$p.Shapes.Count
   $null=Put-Text $p 'label-b' 5.5 1.8 2.7 .5 "LAB-B updated`n192.0.2.2/29" 12
   if((Find-Shape $p 'label-b').ID -ne $id -or $p.Shapes.Count -ne $count){throw 'Named patch created a duplicate'}
   $lineCount=@($p.Shapes|Where-Object{$_.OneD}).Count
   if($mode -eq 'Layout' -and $lineCount -ne 0){throw 'Layout view unexpectedly has links'}
   $checks+=[pscustomobject]@{View=$mode;Lines=$lineCount;StableNamedPatch=$true}
   $exports+=Export-Page $p $OutputDirectory
  }
  $null=$doc.Save()
  [pscustomobject]@{Output=$OutputPath;Backup=$backup;Pages=$doc.Pages.Count;Saved=[bool]$doc.Saved;Views=$checks;Exports=$exports}
 } finally {
  if($null -ne $doc -and $doc.Saved){$null=$doc.Close()}
  if($openedStencil){$null=$st.Close()}
 }
}
