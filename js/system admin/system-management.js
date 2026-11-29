import { confirmAction, confirmDiscard, showSuccessAlert, showErrorAlert } from '../action-confirmation.js';
import { supabase } from '../supabase-init.js';
import { reverseGeocode } from '../citizen-address.js';
let activeBinId = null;
let registrationInProgress = false;
let duplicateCheckTimer = null;
let duplicateCheckVersion = 0;
let registrationToastTimer = null;
let installationMap = null;
let installationMarker = null;
let selectedInstallation = null;
let locationConfirmed = false;
let installationGeocodeRequestId = 0;

document.addEventListener('DOMContentLoaded', () => {
    // Open Modal
    const addBtn = document.querySelector('.add-btn');
    if (addBtn) {
        addBtn.onclick = () => {
            const modal = document.getElementById('register-modal');
            if (modal) {
                modal.style.display = 'flex';
                initializeInstallationLocationSelector();
            }
        };
    }

    // Attach click listener directly to confirm button
    const confirmBtn = document.querySelector('#register-modal .confirm-btn');
    if (confirmBtn) {
        confirmBtn.onclick = (e) => {
            e.preventDefault();
            processRegistration();
        };
    }

    ['new-bin-id'].forEach(inputId => {
        const input = document.getElementById(inputId);
        if (input) input.addEventListener('input', scheduleDuplicateCheck);
    });

    // Attach click listener to cancel button
    const cancelBtn = document.querySelector('#register-modal .cancel-btn');
    if (cancelBtn) {
        cancelBtn.onclick = async (e) => {
            e.preventDefault();
            const hasDraft = [...document.querySelectorAll('#register-modal input')].some(input => input.value);
            if (hasDraft && !await confirmDiscard('The bin registration details you entered will be lost.')) return;
            closeRegisterModal();
        };
    }

    const removeBtn = document.getElementById('remove-bin-btn');
    if (removeBtn) {
        removeBtn.addEventListener('click', (e) => {
            e.preventDefault();
            e.stopPropagation();
            if (activeBinId) removeBin(activeBinId, e);
        });
    }

    loadRegisteredBins();

    // Auto-refresh UI every 10 seconds to dynamically update active/offline status based on time
    setInterval(() => {
        if (activeBinId) {
            startLiveUpdate(activeBinId);
        } else {
            loadRegisteredBins();
        }
    }, 10000);
});

// Helper function to dynamically derive connection state from last_sync
function getDeviceOnlineStatus(lastSyncTimestamp, rawStatus) {
    if (String(rawStatus).toLowerCase() === "offline") return 'OFFLINE';
    if (!lastSyncTimestamp) return 'OFFLINE';

    const lastSyncTime = new Date(lastSyncTimestamp).getTime();
    const currentTime = Date.now();
    const OFFLINE_THRESHOLD = 60000; // 60 seconds

    return (currentTime - lastSyncTime < OFFLINE_THRESHOLD) ? 'ACTIVE' : 'OFFLINE';
}

function getBinInstallationLocation(bin) {
    const label = String(bin.installation_location_label || '').trim();
    if (label) return label;

    const parts = [bin.street, bin.barangay]
        .map(value => String(value || '').trim())
        .filter(value => value && !/^(unassigned|unknown|n\/a|not specified|global)$/i.test(value));

    return parts.join(', ') || 'Installation location not specified';
}

function getBinIdVariants(value) {
    const binId = String(value || '').trim();
    const normalizedId = binId.replace(/^bin_/i, '');
    return [...new Set([binId, normalizedId, normalizedId && `bin_${normalizedId}`].filter(Boolean))];
}

function getBinLocationLabel(bin) {
    return getBinInstallationLocation(bin);
}

async function loadRegisteredBins() {
    const list = document.getElementById('bins-list');
    if (!list) return;
    
    try {
        const { data, error } = await supabase.from('bins').select('*').order('id');
        if (error) throw error;
        list.innerHTML = ''; 
        
        let total = 0, active = 0, offline = 0;

        if (!data || data.length === 0) {
            updateSummary(0, 0, 0);
            return;
        }

        for (const bin of data) {
            if (!bin) continue;

            const binId = bin.id;
            total++;

            // Dynamically calculate status instead of hardcoding
            const calculatedStatus = getDeviceOnlineStatus(bin.last_sync, bin.status);
            const isOffline = calculatedStatus === 'OFFLINE';

            if (isOffline) {
                offline++;
            } else {
                active++;
            }

            const displayStatus = isOffline ? "OFFLINE" : (bin.status || "AVAILABLE").toUpperCase();
            const statusColor = isOffline ? "#999999" : getStatusColor(bin.status);

            const card = document.createElement('div');
            card.className = 'bin-card';
            card.onclick = () => startLiveUpdate(binId);
            
            card.innerHTML = `
                <div>
                    <h3 style="font-size: 0.95rem; color: #333;">Smart Bin #${binId.replace('bin_', '')}</h3>
                        <p id="list-status-${binId}" style="font-size: 0.8rem; color: ${statusColor};">
                        <span class="bin-location"></span> - ${displayStatus}
                    </p>
                </div>
                <span style="color: #ccc; font-weight: bold;">›</span>
            `;
            card.querySelector('.bin-location').textContent = getBinLocationLabel(bin);
            list.appendChild(card);
        }
        updateSummary(total, active, offline);
    } catch (err) {
        console.error("Load error:", err);
    }
}

function startLiveUpdate(binId) {
    toggleView('realtime');
    const statusBox = document.getElementById('active-bin-details');
    const removeBtn = document.getElementById('remove-bin-btn');

    activeBinId = binId;

    if (removeBtn) removeBtn.style.display = 'block';

    const fetchLatest = async () => {
        try {
            const { data: bin, error } = await supabase.from('bins').select('*').eq('id', binId).maybeSingle();
            if (error) throw error;

            if (bin) {
                const calculatedStatus = getDeviceOnlineStatus(bin.last_sync, bin.status);
                const isOffline = calculatedStatus === 'OFFLINE';
                
                const currentStatus = isOffline ? 'OFFLINE' : (bin.status || "available").toLowerCase();
                const color = isOffline ? '#999999' : (currentStatus === 'full' ? '#FF3B30' : '#99CC33');
                
                if (statusBox) {
                        statusBox.innerHTML = `
                        <p class="sync-text">Location: <span>${bin.lat || '0'}, ${bin.lng || '0'}</span></p>
                        <p class="sync-text">Installation location: <span class="bin-location"></span></p>
                        <p class="sync-text">Last Sync: <span>${bin.last_sync ? new Date(bin.last_sync).toLocaleTimeString() : 'Never'}</span></p>
                        <div class="connection-status" style="color: ${color}">
                            <div class="check-circle" style="background: ${color}">${isOffline ? '!' : '✓'}</div>
                            <span class="status-label">Live Status: ${currentStatus.toUpperCase()}</span>
                        </div>
                    `;
                    statusBox.querySelector('.bin-location').textContent = getBinLocationLabel(bin);
                }
            } else {
                toggleView('list');
            }
        } catch (err) {
            console.error("Live update error:", err);
        }
    };

    fetchLatest();
}

async function removeBin(binId, e) {
    if (e) {
        e.preventDefault();
        e.stopPropagation();
    }

    let binIdToDelete = String(binId || '').trim();
    if (!binIdToDelete) return;

    if (!await confirmAction({
        title: `Remove Smart Bin #${binIdToDelete.replace('bin_', '')}?`,
        message: 'This removes the bin from BinSense and may affect users linked to it.',
        action: 'Remove',
        cancel: 'Cancel',
        tone: 'danger'
    })) return;

    try {
        if (!binIdToDelete.startsWith('bin_')) {
            const { data: matchingBin, error: lookupError } = await supabase
                .from('bins')
                .select('id')
                .in('id', [binIdToDelete, `bin_${binIdToDelete}`])
                .maybeSingle();
            if (lookupError) throw lookupError;
            if (matchingBin) binIdToDelete = matchingBin.id;
        }

        const { error } = await supabase.from('bins').delete().eq('id', binIdToDelete);
        if (error) throw error;

                activeBinId = null;
        toggleView('list');
        await loadRegisteredBins();
        await showSuccessAlert('Bin removed', 'The smart bin was removed successfully.');
    } catch (error) {
        console.error("Removal Error:", error);
        await showErrorAlert('Failed to remove bin', error.message || 'An error occurred while removing the bin.');
    }
}

function getStatusColor(status) {
    const s = String(status || "").toLowerCase();
    if (s === 'full') return '#FF3B30'; 
    if (s === 'available' || s === 'online') return '#99CC33'; 
    if (s === 'filling') return '#FFCC00'; 
    return '#999999'; 
}

function updateSummary(total, active, offline) {
    if (document.getElementById('total-count')) document.getElementById('total-count').innerText = total;
    if (document.getElementById('active-count')) document.getElementById('active-count').innerText = active;
    if (document.getElementById('offline-count')) document.getElementById('offline-count').innerText = offline;
}

async function loadApprovedLocations() {
    const select = document.getElementById('approved-bin-location');
    if (!select) return;

    const { data, error } = await supabase
        .from('approved_bin_installation_locations')
        .select('id, label, lat, lng')
        .eq('active', true)
        .order('label');

    if (error) {
        console.warn('Approved installation locations unavailable:', error);
        return;
    }

    select.querySelectorAll('option:not(:first-child)').forEach(option => option.remove());
    (data || []).forEach(site => {
        const option = document.createElement('option');
        option.value = String(site.id);
        option.dataset.lat = String(site.lat);
        option.dataset.lng = String(site.lng);
        option.dataset.label = site.label;
        option.textContent = site.label;
        select.appendChild(option);
    });
}

function setInstallationSelection(lat, lng, label, source) {
    if (!Number.isFinite(lat) || !Number.isFinite(lng) ||
        lat < -90 || lat > 90 || lng < -180 || lng > 180) return;

    const requestId = ++installationGeocodeRequestId;
    selectedInstallation = { lat, lng, label: String(label || '').trim(), source };
    locationConfirmed = false;
    document.getElementById('confirm-bin-location').checked = false;

    const labelInput = document.getElementById('new-bin-location-label');
    if (labelInput) labelInput.value = selectedInstallation.label;

    const preview = document.getElementById('selected-location-preview');
    if (preview) {
        preview.textContent = `${selectedInstallation.label || 'Location label not specified'} — ${lat}, ${lng}`;
    }
    setInstallationGeocodeMessage('');

    if (installationMarker) installationMarker.setLatLng([lat, lng]);
    else if (installationMap) installationMarker = L.marker([lat, lng], { draggable: true }).addTo(installationMap);
    if (installationMarker) {
        installationMarker.off('dragend');
        installationMarker.on('dragend', event => {
            const position = event.target.getLatLng();
            setInstallationSelection(position.lat, position.lng, '', 'map');
        });
    }
    if (installationMap) installationMap.setView([lat, lng], 17);
    if (source === 'map') lookupInstallationAddress(lat, lng, requestId);
    else setInstallationGeocodeMessage('Predefined installation location label selected.');
}

function setInstallationGeocodeMessage(message) {
    const status = document.getElementById('new-bin-location-error');
    if (!status) return;
    status.textContent = message;
    status.hidden = !message;
}

function formatInstallationAddress(address) {
    const houseAndStreet = [address.houseNumber, address.streetName]
        .map(value => String(value || '').trim())
        .filter(Boolean)
        .join(' ');
    const parts = [
        houseAndStreet,
        address.barangay,
        address.cityMunicipality,
        address.province,
        address.postalCode
    ].map(value => String(value || '').trim())
        .filter(value => value && !/^(unassigned|unknown|n\/a|not specified|global)$/i.test(value));
    return parts.filter((value, index) =>
        parts.findIndex(part => part.toLowerCase() === value.toLowerCase()) === index
    ).join(', ');
}

async function lookupInstallationAddress(lat, lng, requestId) {
    setInstallationGeocodeMessage('Looking up the installation address...');
    try {
        const address = await reverseGeocode(lat, lng);
        if (requestId !== installationGeocodeRequestId ||
            selectedInstallation?.lat !== lat ||
            selectedInstallation?.lng !== lng) return;

        const label = formatInstallationAddress(address);
        if (!label) {
            setInstallationGeocodeMessage('No readable address was found. Enter the installation label manually.');
            return;
        }

        selectedInstallation.label = label;
        const labelInput = document.getElementById('new-bin-location-label');
        if (labelInput) labelInput.value = label;

        locationConfirmed = false;
        document.getElementById('confirm-bin-location').checked = false;
        const preview = document.getElementById('selected-location-preview');
        if (preview) preview.textContent = `${label} — ${lat}, ${lng}`;

        const complete = Boolean(address.streetName && address.cityMunicipality);
        setInstallationGeocodeMessage(complete
            ? 'Address detected. Review or edit the label before confirming.'
            : 'Address details are incomplete. Review or enter the label manually.');
    } catch (error) {
        if (requestId !== installationGeocodeRequestId ||
            selectedInstallation?.lat !== lat ||
            selectedInstallation?.lng !== lng) return;
        console.warn('Smart bin installation address lookup failed:', error);
        setInstallationGeocodeMessage('Address lookup failed. Enter the installation label manually.');
    }
}

function initializeInstallationLocationSelector() {
    const mapElement = document.getElementById('bin-installation-map');
    if (!mapElement || typeof L === 'undefined') return;

    if (!installationMap) {
        installationMap = L.map(mapElement).setView([14.835450894364168, 120.28780553731539], 15);
        L.tileLayer('https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png', {
            maxZoom: 19,
            attribution: '&copy; OpenStreetMap contributors'
        }).addTo(installationMap);

        installationMap.on('click', event => {
            document.getElementById('approved-bin-location').value = '';
            setInstallationSelection(event.latlng.lat, event.latlng.lng, '', 'map');
        });
    } else {
        installationMap.invalidateSize();
    }

    const approvedSelect = document.getElementById('approved-bin-location');
    if (approvedSelect) {
        approvedSelect.onchange = () => {
            const option = approvedSelect.options[approvedSelect.selectedIndex];
            if (!option?.value) {
                document.getElementById('selected-location-preview').textContent =
                    selectedInstallation ? `${selectedInstallation.label || 'Selected location'} — ${selectedInstallation.lat}, ${selectedInstallation.lng}` : 'No location selected';
                return;
            }
            setInstallationSelection(Number(option.dataset.lat), Number(option.dataset.lng),
                option.dataset.label || option.textContent, 'predefined');
        };
    }

    document.getElementById('confirm-bin-location')?.addEventListener('change', event => {
        locationConfirmed = event.target.checked && Boolean(selectedInstallation);
    });
    const locationLabelInput = document.getElementById('new-bin-location-label');
    if (locationLabelInput) locationLabelInput.oninput = event => {
        if (!selectedInstallation) return;
        installationGeocodeRequestId++;
        selectedInstallation.label = event.target.value.trim();
        locationConfirmed = false;
        document.getElementById('confirm-bin-location').checked = false;
        const preview = document.getElementById('selected-location-preview');
        if (preview) preview.textContent =
            `${selectedInstallation.label || 'Location label not specified'} — ${selectedInstallation.lat}, ${selectedInstallation.lng}`;
        setInstallationGeocodeMessage('Manual location label entered.');
    };

    loadApprovedLocations();
}

function toggleView(view) {
    const listView = document.getElementById('device-list-view');
    const realtimeView = document.getElementById('realtime-status-view');
    const appContainer = document.getElementById('app-container');

    if (view === 'realtime') {
        if (listView) listView.style.display = 'none';
        if (realtimeView) realtimeView.style.display = 'block';
        if (appContainer) appContainer.classList.add('real-time-mode');
    } else {
        activeBinId = null;
        if (realtimeView) realtimeView.style.display = 'none';
        if (listView) listView.style.display = 'block';
        if (appContainer) appContainer.classList.remove('real-time-mode');
        document.getElementById('remove-bin-btn')?.style.setProperty('display', 'none');
        loadRegisteredBins(); 
    }
}

function closeRegisterModal() {
    const modal = document.getElementById('register-modal');
    if (modal) modal.style.display = 'none';

    installationGeocodeRequestId++;
    clearTimeout(duplicateCheckTimer);
    duplicateCheckVersion++;
    ['new-bin-id', 'new-bin-location-label'].forEach(inputId => {
        const input = document.getElementById(inputId);
        if (input) input.value = '';
    });
    document.getElementById('approved-bin-location')?.replaceChildren(
        new Option('Pin a location on the map', '')
    );
    document.getElementById('confirm-bin-location').checked = false;
    document.getElementById('selected-location-preview').textContent = 'No location selected';
    setInstallationGeocodeMessage('');
    selectedInstallation = null;
    locationConfirmed = false;
    if (installationMarker) {
        installationMap.removeLayer(installationMarker);
        installationMarker = null;
    }
    clearRegistrationFieldErrors();
}

function setRegistrationFieldError(inputId, message) {
    const input = document.getElementById(inputId);
    const error = document.getElementById(`${inputId}-error`);
    if (!input || !error) return;

    error.textContent = message;
    error.hidden = !message;
    if (message) {
        input.setAttribute('aria-invalid', 'true');
        input.setAttribute('aria-describedby', error.id);
    } else {
        input.removeAttribute('aria-invalid');
        input.removeAttribute('aria-describedby');
    }
}

function clearRegistrationFieldErrors() {
    setRegistrationFieldError('new-bin-id', '');
    setRegistrationFieldError('new-bin-location-label', '');
}

function showRegistrationToast(message, isError = false) {
    const toast = document.getElementById('register-toast');
    if (!toast) return;

    clearTimeout(registrationToastTimer);
    toast.textContent = message;
    toast.classList.toggle('error', isError);
    toast.setAttribute('role', isError ? 'alert' : 'status');
    toast.setAttribute('aria-live', isError ? 'assertive' : 'polite');
    toast.hidden = false;
    registrationToastTimer = setTimeout(() => {
        toast.hidden = true;
    }, 4000);
}

function getRegistrationValues() {
    return {
        rawId: document.getElementById('new-bin-id')?.value.trim() || '',
        lat: selectedInstallation ? String(selectedInstallation.lat) : '',
        lng: selectedInstallation ? String(selectedInstallation.lng) : '',
        locationLabel: document.getElementById('new-bin-location-label')?.value.trim() || ''
    };
}

async function findExistingBinData(rawId, lat, lng) {
    const binNumber = rawId.replace(/^bin_/, '');
    const latitude = Number(lat);
    const longitude = Number(lng);
    const hasValidCoordinates = lat !== '' && lng !== '' &&
        Number.isFinite(latitude) && Number.isFinite(longitude) &&
        Math.abs(latitude) <= 90 && Math.abs(longitude) <= 180;

    if (!binNumber && !hasValidCoordinates) {
        return { duplicateId: false, duplicateCoordinates: false };
    }

    const idCandidates = [binNumber, `bin_${binNumber}`];
    const idLookup = binNumber
        ? supabase.from('bins').select('id').in('id', idCandidates).limit(1)
        : Promise.resolve({ data: [], error: null });
    const coordinateLookup = hasValidCoordinates
        ? supabase.from('bins').select('id').eq('lat', latitude).eq('lng', longitude).limit(1)
        : Promise.resolve({ data: [], error: null });
    const [idResult, coordinateResult] = await Promise.all([idLookup, coordinateLookup]);
    if (idResult.error) throw idResult.error;
    if (coordinateResult.error) throw coordinateResult.error;

    return {
        duplicateId: Boolean(idResult.data?.length),
        duplicateCoordinates: Boolean(coordinateResult.data?.length)
    };
}

function showDuplicateErrors(duplicateId, duplicateCoordinates) {
    setRegistrationFieldError('new-bin-id', duplicateId ? 'This Bin ID exists.' : '');
    if (duplicateCoordinates) {
        setRegistrationFieldError('new-bin-location-label', 'These coordinates already belong to a registered bin.');
    } else {
        setRegistrationFieldError('new-bin-location-label', '');
    }
}

function scheduleDuplicateCheck() {
    clearTimeout(duplicateCheckTimer);
    const version = ++duplicateCheckVersion;
    clearRegistrationFieldErrors();

    duplicateCheckTimer = setTimeout(async () => {
        const { rawId, lat, lng } = getRegistrationValues();
        try {
            const { duplicateId, duplicateCoordinates } = await findExistingBinData(rawId, lat, lng);
            if (version === duplicateCheckVersion) {
                showDuplicateErrors(duplicateId, duplicateCoordinates);
            }
        } catch (error) {
            console.error('Unable to check for existing bin data:', error);
        }
    }, 250);
}

async function processRegistration() {
    if (registrationInProgress) return;

    const { rawId, lat, lng, locationLabel } = getRegistrationValues();

    clearRegistrationFieldErrors();
    if (!rawId || !lat || !lng || !locationConfirmed) {
        if (!rawId) setRegistrationFieldError('new-bin-id', 'Enter a Bin ID.');
        if (!lat || !lng) setRegistrationFieldError('new-bin-location-label', 'Select and confirm an installation location.');
        else if (!locationConfirmed) setRegistrationFieldError('new-bin-location-label', 'Confirm the selected installation location.');
        document.querySelector('#register-modal [aria-invalid="true"]')?.focus();
        return;
    }

    if (!locationLabel) {
        setRegistrationFieldError('new-bin-location-label', 'Enter or review the installation location label.');
        document.getElementById('new-bin-location-label')?.focus();
        return;
    }

    const binNumber = rawId.replace(/^bin_/, '');
    if (!binNumber) {
        setRegistrationFieldError('new-bin-id', 'Enter a valid Bin ID.');
        document.getElementById('new-bin-id')?.focus();
        return;
    }

    const latitude = Number(lat);
    const longitude = Number(lng);
    const invalidLatitude = !Number.isFinite(latitude) || Math.abs(latitude) > 90;
    const invalidLongitude = !Number.isFinite(longitude) || Math.abs(longitude) > 180;
    if (invalidLatitude || invalidLongitude) {
        setRegistrationFieldError('new-bin-location-label', 'The selected coordinates are invalid.');
        document.querySelector('#register-modal [aria-invalid="true"]')?.focus();
        return;
    }

    const newBinData = {
        id: rawId,
        status: "available",
        lat: latitude,
        lng: longitude,
        installation_location_label: locationLabel,
        level: 0,
        volume: 0
    };

    const registerButton = document.querySelector('#register-modal .confirm-btn');
    registrationInProgress = true;
    if (registerButton) registerButton.disabled = true;

    try {
        const { duplicateId, duplicateCoordinates } = await findExistingBinData(rawId, lat, lng);
        if (duplicateId || duplicateCoordinates) {
            showDuplicateErrors(duplicateId, duplicateCoordinates);
            return;
        }

        const { error } = await supabase.from('bins').insert([newBinData]);
        if (error?.code === '23505') {
            setRegistrationFieldError('new-bin-id', 'This Bin ID exists.');
            return;
        }

        if (error) {
            console.error("Database Save Error:", error);
            showRegistrationToast(`Database Error: ${error.message}`, true);
            return;
        }

        showRegistrationToast(`Smart Bin #${rawId} successfully registered.`);
        closeRegisterModal();
        await loadRegisteredBins();
    } catch (error) {
        console.error("Registration Error Details:", error);
        showRegistrationToast(`Unable to register the bin: ${error.message}`, true);
    } finally {
        registrationInProgress = false;
        if (registerButton) registerButton.disabled = false;
    }
}

// Global scope bindings
window.closeRegisterModal = closeRegisterModal;
window.processRegistration = processRegistration;
window.toggleView = toggleView;

// Supabase Realtime Subscription
supabase.channel('system-management-bins')
    .on('postgres_changes', { event: '*', schema: 'public', table: 'bins' }, () => {
        if (activeBinId) startLiveUpdate(activeBinId);
        else loadRegisteredBins();
    })
    .subscribe();