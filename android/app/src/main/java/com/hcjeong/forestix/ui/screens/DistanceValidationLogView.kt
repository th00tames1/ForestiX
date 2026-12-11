package com.hcjeong.forestix.ui.screens

import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.hcjeong.forestix.common.UnitSystem
import com.hcjeong.forestix.LocalAppEnvironment
import com.hcjeong.forestix.data.fieldstudy.DistanceValidationLog
import kotlinx.coroutines.*
import java.io.File
import java.util.Locale

@OptIn(ExperimentalFoundationApi::class)
@Composable internal fun ValidationTreeRow(
    tree: DistanceValidationLog.Tree,
    selecting: Boolean = false,
    selected: Boolean = false,
    select: () -> Unit,
    open: () -> Unit,
){
    Row(Modifier.fillMaxWidth().combinedClickable(onClick=open, onLongClick=select).padding(vertical=10.dp),verticalAlignment=Alignment.CenterVertically){
        if (selecting) {
            Checkbox(checked = selected, onCheckedChange = null)
            Spacer(Modifier.width(10.dp))
        }
        Column(Modifier.weight(1f)){Text(tree.treeID,style=MaterialTheme.typography.titleMedium)
            Text(tree.date.take(16).replace('T',' ')+" UTC",style=MaterialTheme.typography.bodySmall)}
        Text("${tree.stations.size}/5" + if (selecting) "" else "  ›")
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable internal fun ValidationTreeDetail(tree:DistanceValidationLog.Tree,root:File,close:()->Unit,saved:()->Unit){
    val scope=rememberCoroutineScope()
    val settings by LocalAppEnvironment.current.settings.state.collectAsStateWithLifecycle()
    val heightInFeet = settings.unitSystem == UnitSystem.IMPERIAL
    val heightUnit = if (heightInFeet) "ft" else "m"
    var tape by rememberSaveable(tree.id){mutableStateOf(tree.tape?.toString().orEmpty())}
    var caliper by rememberSaveable(tree.id){mutableStateOf(tree.caliper?.toString().orEmpty())}
    var clinometer by rememberSaveable(tree.id,heightInFeet){
        mutableStateOf(DistanceValidationLog.heightInput(tree.clinometerHeightM,heightInFeet))
    }
    var laser by rememberSaveable(tree.id,heightInFeet){
        mutableStateOf(DistanceValidationLog.heightInput(tree.laserHeightM,heightInFeet))
    }
    var busy by remember{mutableStateOf(false)};var error by remember{mutableStateOf<String?>(null)}
    val editable=!busy && tree.issue==null
    ModalBottomSheet(onDismissRequest={if(!busy)close()},sheetState=rememberModalBottomSheetState(skipPartiallyExpanded=true)){
        Column(Modifier.fillMaxWidth().imePadding().verticalScroll(rememberScrollState()).padding(16.dp),
            verticalArrangement=Arrangement.spacedBy(8.dp)){
            Text(tree.treeID,style=MaterialTheme.typography.titleLarge)
            Text("DBH by distance",style=MaterialTheme.typography.titleSmall)
            for(n in 1..5){val s=tree.stations[n]
                Row(Modifier.fillMaxWidth(),horizontalArrangement=Arrangement.SpaceBetween){
                    Text("$n m");Text(s?.cm?.let{String.format(Locale.US,"%.2f cm",it)}
                        ?:if(s!=null)"Saved · no Auto DBH" else if(tree.issue==null)"Not captured" else "Unavailable")
                }}
            tree.height?.let{Text(String.format(Locale.US,"Height: %.2f m",it))}
            Text("Reference diameters · optional",style=MaterialTheme.typography.titleSmall)
            for(isTape in listOf(true,false))OutlinedTextField(value=if(isTape)tape else caliper,
                onValueChange={if(isTape)tape=it else caliper=it;error=null},
                modifier=Modifier.fillMaxWidth(),singleLine=true,enabled=editable,
                label={Text(if(isTape)"D-tape (cm)" else "Caliper (cm)")},keyboardOptions=KeyboardOptions(keyboardType=KeyboardType.Decimal))
            tree.legacy?.let{Text("Earlier reference (method unknown): $it cm")}
            Text("Reference heights · optional",style=MaterialTheme.typography.titleSmall)
            OutlinedTextField(clinometer,{clinometer=it;error=null},Modifier.fillMaxWidth(),
                singleLine=true,enabled=editable,label={Text("Clinometer ($heightUnit)")},
                keyboardOptions=KeyboardOptions(keyboardType=KeyboardType.Decimal))
            OutlinedTextField(laser,{laser=it;error=null},Modifier.fillMaxWidth(),
                singleLine=true,enabled=editable,label={Text("Laser ($heightUnit)")},
                keyboardOptions=KeyboardOptions(keyboardType=KeyboardType.Decimal))
            (tree.issue?:error)?.let{Text(it,color=MaterialTheme.colorScheme.error)}
            Button(enabled=editable,onClick={
                val a=tape;val b=caliper;val c=clinometer;val d=laser;busy=true;error=null
                scope.launch{
                    try{withContext(Dispatchers.IO){DistanceValidationLog.update(tree,a,b,root,c,d,heightInFeet)};saved()}
                    catch(e:CancellationException){throw e}
                    catch(e:Exception){error=e.message?:"Could not save references."}
                    finally{busy=false}
                }
            }){Text(if(busy)"Saving…" else "Save references")}
        }
    }
}
